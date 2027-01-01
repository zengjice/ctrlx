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
    var existingConfigurations: [AgentWorkflowDefinitionSummary] = []
    var onStart: ((AgentWorkflowDefinitionSummary) -> Void)?
    @State private var scenario: AgentWorkflowScenario?
    @State private var blank = false
    @State private var showingAdvancedOptions = false
    @State private var occupancy: AgentWorkflowOccupancy
    @State private var recentWorkflowRuns: [AgentWorkflowRecentRun]
    @State private var explicitSelectedAgentIDsByRoleID: [UUID: AgentID] = [:]
    @State private var occupancyHydrationRoleID: UUID?
    @State private var refreshingOccupancy = false
    @State private var occupancyGeneration = 0
    @State private var occupancyRefreshRequest = 0
    private let expectedRevision: Int?
    private let initialHadWorkingDirectory: Bool
    private let readInstances: ((Bool) async throws -> [AgentWorkflowInstance])?
    private let readAttachments: (() async throws -> [UUID: AgentWorkflowAttachment])?
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var draft: AgentWorkflowDefinition
    @State private var instances: [AgentWorkflowInstance] = []
    @State private var launchCatalog: AgentWorkflowLaunchCatalog?
    @State private var sessionDirectories: [AgentWorkflowSessionReference: String] = [:]
    @State private var legacyRoleIDs: Set<UUID>
    @State private var loadedInstances: Bool
    @State private var agentError: String?
    @State private var error: String?
    @State private var saving = false
    @State private var refreshing = false
    @State private var refreshGeneration: UInt64 = 0
    @State private var creation: AgentWorkflowAgentCreation?
    @State private var showingCreation = false
    @State private var loadingCreation = false
    @State private var createdAgent: AgentWorkflowCreatedAgent?
    @State private var attachments: [UUID: AgentWorkflowAttachment] = [:]
    @State private var importedIDs: Set<UUID> = []
    @State private var importing = false
    @State private var activeImport: AgentWorkflowImageImport?
    @State private var showingAgentPicker = false
    @State private var choosingRoleForStep: UUID?
    @State private var choosingRoleAgent: AgentWorkflowParticipant?
    @State private var autoCreatingRole: AgentWorkflowParticipant?
    @State private var creatingRoleID: UUID?
    @State private var addingAfterLoopFrom: UUID?
    @State private var showingInitialTask = false
    @State private var showingAgents = false
    @State private var showingExecution = false
    @State private var expandedStepID: UUID?
    @State private var moveIssue: String?

    init(
        endpoint: AgentWorkflowEndpoint, definition: AgentWorkflowDefinition, isNew: Bool,
        createAgent: ((UUID) async throws -> AgentWorkflowAgentCreation)?,
        existingConfigurations: [AgentWorkflowDefinitionSummary] = [],
        initialActiveRuns: [AgentWorkflowRunSummary]? = nil,
        onStart: ((AgentWorkflowDefinitionSummary) -> Void)? = nil,
        initialScenario: AgentWorkflowScenario? = nil,
        initialBlank: Bool = false,
        expandRolesOnOpen: Bool = false,
        initialInstances: [AgentWorkflowInstance]? = nil,
        readInstances: ((Bool) async throws -> [AgentWorkflowInstance])? = nil,
        readAttachments: (() async throws -> [UUID: AgentWorkflowAttachment])? = nil
    ) {
        self.existingConfigurations = existingConfigurations
        self.onStart = onStart
        self.endpoint = endpoint
        self.isNew = isNew
        self.createAgent = createAgent
        self.expectedRevision = isNew ? nil : definition.revision
        self.initialHadWorkingDirectory = !isNew && definition.normalizedWorkingDirectoryInput != nil
        self.readInstances = readInstances
        self.readAttachments = readAttachments
        self._scenario = State(initialValue: initialScenario)
        self._blank = State(initialValue: initialBlank)
        self._showingAgents = State(initialValue: expandRolesOnOpen)
        self._occupancy = State(initialValue: AgentWorkflowOccupancy(runs: initialActiveRuns))
        self._recentWorkflowRuns = State(
            initialValue: initialActiveRuns.map { AgentWorkflowRecentRunLoader.allBaselineRuns(from: $0) } ?? []
        )
        self._instances = State(initialValue: initialInstances ?? [])
        self._loadedInstances = State(initialValue: initialInstances != nil)
        var editable = definition.resolvingAgents(in: initialInstances ?? [])
        self._legacyRoleIDs = State(initialValue: definition.usesRoles == true ? [] : Set(editable.agents.filter { editable.agentTargets?[$0.id] == nil }.map(\.id)))
        editable.migrateToRoles(from: initialInstances ?? [])
        for index in editable.nodes.indices {
            editable.nodes[index].initialTask = definition.initialTask(for: definition.nodes[index])
        }
        self._draft = State(initialValue: editable)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Workflow") {
                    TextField("Workflow name (required)", text: $draft.name)
                        .accessibilityIdentifier("workflow-name-field")
                    if isNameEmpty {
                        Text("Required · enter a workflow name to save.")
                            .font(.caption)
                            .foregroundStyle(.orange)
                            .accessibilityIdentifier("workflow-name-required-hint")
                    }
                    DisclosureGroup(isExpanded: expansion($showingInitialTask)) {
                        if let hint = scenario?.taskHint ?? draft.template?.taskHint, !hint.isEmpty {
                            Text(hint).font(.callout).foregroundStyle(.secondary)
                        }
                        taskInput("Default task (optional)", input: $draft.initialInput)
                        Text("Optional default task saved with this configuration. Leave blank for reusable templates and fill the task when starting each run.")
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
                    DisclosureGroup(isExpanded: expansion($showingAdvancedOptions)) {
                        VStack(alignment: .leading, spacing: 6) {
                            TextField("Target working folder (optional)", text: Binding(
                                get: { draft.workingDirectory ?? "" },
                                set: { draft.workingDirectory = $0.isEmpty ? nil : $0 }
                            ))
                            .accessibilityIdentifier("workflow-target-directory-field")
                            if !endpoint.supportsDirectoryGuard {
                                Text("Update CtrlX on the Host Mac to save a workflow target working folder.")
                                    .font(.caption).foregroundStyle(.orange)
                                    .accessibilityIdentifier("workflow-target-directory-unsupported")
                            } else {
                                Text("Optional folder checked before starting and used as the default for auto-created roles. Existing Agents are not changed automatically.")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            let roleDirChoices = quickTargetDirectoryChoices
                            if !roleDirChoices.isEmpty || draft.normalizedWorkingDirectoryInput != nil {
                                HStack(spacing: 12) {
                                    ForEach(roleDirChoices, id: \.roleID) { choice in
                                        Button("Use \(choice.roleName)") {
                                            draft.workingDirectory = choice.directory
                                        }
                                        .buttonStyle(.borderless)
                                        .font(.caption)
                                        .accessibilityIdentifier("workflow-target-directory-pick-\(choice.roleID)")
                                    }
                                    if draft.normalizedWorkingDirectoryInput != nil {
                                        Button("Clear target folder") {
                                            draft.workingDirectory = nil
                                        }
                                        .buttonStyle(.borderless)
                                        .font(.caption)
                                        .accessibilityIdentifier("workflow-target-directory-clear")
                                    }
                                }
                            }
                        }
                        TextField("Tags (comma separated)", text: Binding(get: { (draft.tags ?? []).joined(separator: ", ") }, set: { text in
                            let tags = text.split(separator: ",").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
                            draft.tags = tags.isEmpty ? nil : tags
                        }))
                        Toggle("Notify when individual Agents finish", isOn: Binding(
                            get: { draft.notifyOnAgentCompletion == true },
                            set: { draft.notifyOnAgentCompletion = $0 ? true : nil }
                        ))
                    } label: {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("More options")
                            Text(advancedOptionsSummary).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        }
                    }.disclosureGroupStyle(AgentWorkflowEditorDisclosureStyle(id: "workflow-options-toggle", disabled: importing))
                }
                Section {
                    DisclosureGroup(isExpanded: expansion($showingAgents)) {
                        let check = directoryCheck
                        if check.hasWarning {
                            AgentWorkflowDirectoryWarningBanner(check: check, context: .editor)
                        }
                        AgentWorkflowRoles(
                            definition: $draft,
                            instances: instances,
                            occupancy: occupancy,
                            checkingOccupancy: refreshingOccupancy,
                            directoryCheck: check,
                            sessionDirectories: sessionDirectories,
                            homeDirectory: endpoint.hostHomeDirectory,
                            editable: true,
                            chooseAgent: {
                                occupancyHydrationRoleID = $0.id
                                choosingRoleAgent = $0
                            },
                            configureAutoCreate: { role in
                                guard !importing else { return }
                                autoCreatingRole = role
                            },
                            newAgent: createAgent == nil ? nil : { role in
                                guard createdAgent == nil, !importing else { return }
                                creatingRoleID = role.id
                                showingCreation = true
                            },
                            onClearRole: { roleID in
                                guard !importing else { return }
                                if creatingRoleID == roleID {
                                    createdAgent = nil
                                    creatingRoleID = nil
                                }
                                explicitSelectedAgentIDsByRoleID.removeValue(forKey: roleID)
                                AgentWorkflowRoleMatcher.clearAssignment(for: roleID, in: &draft)
                            },
                            onRemoveRole: { roleID in
                                if creatingRoleID == roleID {
                                    createdAgent = nil
                                    creatingRoleID = nil
                                }
                                explicitSelectedAgentIDsByRoleID.removeValue(forKey: roleID)
                            }
                        )
                        if createdAgent != nil {
                            awaitingNewAgentNotice
                        }
                        if let agentError {
                            Text(agentError).font(.callout).foregroundStyle(.red).textSelection(.enabled)
                        }
                        Text("Steps select a role. Each role runs on its assigned Agent and conversation; you can change the Agent before each run.")
                            .font(.caption).foregroundStyle(.secondary)
                    } label: {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("Roles")
                            Text(draft.agents.isEmpty ? "Add roles, then assign their Agents." : draft.agents.map(\.name).joined(separator: ", "))
                                .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                            if directoryCheck.hasWarning {
                                Text(directoryCheck.deviatesFromTargetDirectory
                                    ? "Role folders differ from the workflow target folder."
                                    : "Roles are in different working folders.")
                                    .font(.caption).foregroundStyle(.orange)
                                    .accessibilityIdentifier("workflow-editor-roles-directory-warning")
                            }
                            if
                                loadedInstances, !refreshing, draft.agents.contains(where: {
                                    draft.instance(for: $0.id, in: instances) == nil && draft.launchSpec(for: $0.id) == nil
                                }) {
                                Text("Some roles have no available Agent. Assign one, configure auto-create, or choose before starting.").font(.caption).foregroundStyle(.orange)
                            }
                        }
                    }.disclosureGroupStyle(AgentWorkflowEditorDisclosureStyle(id: "workflow-agents-toggle", disabled: importing))
                }
                if !draft.nodes.isEmpty {
                    Section("Workflow map") {
                        AgentWorkflowDiagram(definition: draft, selectedStepID: expandedStepID) { stepID in
                            guard !importing else { return }
                            expandedStepID = expandedStepID == stepID ? nil : stepID
                        }
                    }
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
                                    Button("Choose role…") {
                                        choosingRoleForStep = node.id
                                        showingAgentPicker = true
                                    }
                                    .accessibilityIdentifier("workflow-step-role-\(node.id)")
                                } else {
                                    Picker("Role", selection: Binding(get: { node.agentInstanceID }, set: { replacement in
                                        guard node.agentInstanceID != replacement else { return }
                                        node.agentInstanceID = replacement
                                        node.modelSelection = nil
                                    })) {
                                        Text("Choose a role").tag(UUID?.none)
                                        ForEach(draft.agents) { role in
                                            Text(role.name).tag(Optional(role.id))
                                        }
                                    }
                                    .pickerStyle(.menu)
                                    .accessibilityIdentifier("workflow-step-role-\(node.id)")
                                }
                                if let instance = draft.instance(for: node.agentInstanceID, in: instances) {
                                    if let issue = instance.capabilityIssue {
                                        Text(issue).font(.caption).foregroundStyle(.orange)
                                    } else if instance.readiness != .ready {
                                        Text(instance.readiness.title).font(.caption).foregroundStyle(.orange)
                                    }
                                }
                            } else if node.kind == .approval {
                                Label("Human approval", symbol: .shield)
                                let hasSingleUpstreamAgent = draft.upstream(of: node.id).count == 1 && draft.upstream(of: node.id).first?.kind == .agent
                                Toggle("Verify local Git HEAD and artifact SHA-256", isOn: Binding(
                                    get: { node.requiresArtifacts == true },
                                    set: { draft.setRequiresArtifacts($0, for: node.id) }
                                ))
                                .accessibilityIdentifier("workflow-approval-requires-artifacts-\(node.id)")
                                .disabled(!hasSingleUpstreamAgent && node.requiresArtifacts != true)
                                Text(node.requiresArtifacts == true ? "The Host checks the upstream JSON manifest, clean tracked Git HEAD and artifact SHA-256 hashes before approval, on approval and before delivery." : "Only the operator can authorize the following action. Approval forwards text only. Rejecting ends the run.")
                                    .font(.caption).foregroundStyle(.secondary)
                                if let notice = draft.approvalArtifactPromptNotice(for: node.id) {
                                    Text(notice.message)
                                        .font(.caption)
                                        .foregroundStyle(notice.isWarning ? .orange : .secondary)
                                }
                            } else {
                                Label("Content step", symbol: .docTextFill).font(.caption).foregroundStyle(.secondary)
                                Text("Prepares text and attachments without calling an Agent. Connect an Agent step to send this material.")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            if node.kind == .approval || node.approvalID != nil {
                                TextField("Instructions for this step", text: $node.input.text, axis: .vertical)
                                Toggle("Include initial task text", isOn: Binding(get: {
                                    node.initialTask != .omit
                                }, set: { node.initialTask = $0 ? .text : .omit }))
                                Text("Approvals and protected actions accept text only.").font(.caption).foregroundStyle(.secondary)
                            } else {
                                taskInput("Instructions or skill for this step", input: $node.input)
                                Toggle("Include initial task", isOn: Binding(get: {
                                    node.initialTask != .omit
                                }, set: { node.initialTask = $0 ? .textAndAttachments : .omit }))
                                    .accessibilityIdentifier("workflow-step-initial-task-\(node.id)")
                                if node.initialTask != .omit, draft.loop != nil, draft.activeNodeIDs(round: 2).contains(node.id) {
                                    Toggle("First round only", isOn: Binding(get: {
                                        node.initialTaskScope == .firstRoundOnly
                                    }, set: { node.initialTaskScope = $0 ? .firstRoundOnly : nil }))
                                        .accessibilityIdentifier("workflow-step-initial-task-scope-\(node.id)")
                                    Text("Sends the initial task and images only on round 1 instead of repeating them each round.")
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                                Text(node.initialTask == .text
                                    ? "Currently includes text only. Turn off and on to also include attachments."
                                    : "When enabled, includes all task text and attachments.")
                                    .font(.caption).foregroundStyle(.secondary)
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
                            NavigationLink(node.kind == .content ? "Preview output" : "Preview task input") {
                                AgentWorkflowInputPreview(definition: draft, node: node, attachments: attachments)
                            }
                            .accessibilityIdentifier("workflow-step-preview-\(node.id)")
                            if node.kind == .agent {
                                if let instance = draft.instance(for: node.agentInstanceID, in: instances) {
                                    Text(instance.displayName).font(.caption).foregroundStyle(.secondary)
                                    Text(instance.workingDirectory).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                                } else if let spec = draft.launchSpec(for: node.agentInstanceID) {
                                    Label("Auto-create · \(spec.summaryText)", symbol: .sparkles).font(.caption).foregroundStyle(.blue)
                                    if let dir = spec.workingDirectory, !dir.isEmpty {
                                        Text(dir).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                                    }
                                }
                                if !draft.requiresApproval(node.id) {
                                    let approvalIssue = draft.approvalInsertionIssue(before: node.id)
                                    Button("Require human approval before this step") {
                                        do { try draft.insertApproval(before: node.id) }
                                        catch { self.error = error.localizedDescription }
                                    }.disabled(importing || approvalIssue != nil)
                                    if let approvalIssue {
                                        Text(approvalIssue).font(.caption).foregroundStyle(.secondary)
                                    }
                                }
                                AgentWorkflowModelSettings(
                                    endpoint: endpoint,
                                    hostID: draft.hostID,
                                    roomID: nil,
                                    instance: draft.instance(for: node.agentInstanceID, in: instances),
                                    launchSpec: draft.launchSpec(for: node.agentInstanceID),
                                    launchWorkingDirectory: launchWorkingDirectory(for: node.agentInstanceID),
                                    remoteHostStatus: nil,
                                    selection: $node.modelSelection
                                )
                                .accessibilityIdentifier("workflow-model-\(node.id)")
                                Picker("Complete step", selection: $node.completion) {
                                    ForEach(AgentWorkflowNode.Completion.allCases, id: \.self) { Text($0.title).tag($0) }
                                }
                                .accessibilityIdentifier("workflow-step-completion-\(node.id)")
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
                                        .accessibilityIdentifier("workflow-step-allows-finish-\(node.id)")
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
                            let targets = draft.nodes.filter { target in
                                draft.edges.contains { $0.source == node.id && $0.target == target.id }
                            }
                            let regular = targets.filter { draft.loopExit?.target != $0.id }
                            Text(regular.isEmpty ? "No downstream steps in this phase." : "Then: " + regular.map { stepTitle($0) }.joined(separator: ", "))
                                .font(.caption).foregroundStyle(.secondary)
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
                                TextField("Maximum rounds", value: Binding(get: { draft.loop?.maximumRounds ?? AgentWorkflowLoop.defaultMaximumRounds }, set: { draft.loop?.maximumRounds = $0 }), format: .number)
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
                if onStart != nil, !draft.nodes.isEmpty {
                    Section {
                        Button("Save and run…") { save(start: true) }
                            .disabled(saving || importing || createdAgent != nil || validationIssue != nil || !endpoint.isConnected)
                            .accessibilityIdentifier("workflow-save-and-run")
                        Text("Review the task, Host and role assignments before starting the saved revision.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                if createdAgent != nil, !showingAgents {
                    Section {
                        awaitingNewAgentNotice
                    }
                }
                if let validationIssue {
                    Section { Text(validationIssue).font(.callout).foregroundStyle(.secondary) }
                }
                if let error = error ?? (showingAgents ? nil : agentError) {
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
                    Button("Save") { save() }
                        .disabled(saving || importing || createdAgent != nil || validationIssue != nil || !endpoint.isConnected)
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
        .sheet(isPresented: $showingCreation, onDismiss: {
            creation = nil
            if createdAgent == nil {
                creatingRoleID = nil
            }
        }) {
            VStack {
                if let creation {
                    let lockedPref = lockedDirectoryForNewAgent(excluding: creatingRoleID)
                    AgentWorkflowNewAgentView(
                        creation: creation,
                        preferredSession: draft.creationSession,
                        preferredDirectory: lockedPref.map { $0.raw ?? $0.normalized },
                        workflowName: draft.name
                    ) {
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
                    creation = AgentWorkflowAgentCreation(
                        hostID: options.hostID,
                        sessions: options.sessions,
                        agents: options.agents,
                        directorySource: options.directorySource
                    ) { session, request in
                        if let locked = lockedDirectoryForNewAgent(excluding: creatingRoleID) {
                            let requestedNorm = AgentWorkflowDirectoryPath.normalize(
                                request.workingDirectory ?? "",
                                homeDirectory: endpoint.hostHomeDirectory
                            )
                            guard !requestedNorm.isEmpty, requestedNorm == locked.normalized else {
                                let display = AgentWorkflowDirectoryPath.boundedForDisplay(
                                    locked.raw ?? locked.normalized,
                                    maxUTF8Bytes: 120
                                )
                                throw AgentWorkflowError("Choose the locked working directory '\(display)' to match the other workflow roles, or clear existing roles first.")
                            }
                        }
                        return try await options.launch(session, request)
                    }
                } catch {
                    if !Task.isCancelled {
                        self.error = error.localizedDescription
                    }
                }
            }
        }
        .sheet(isPresented: $showingAgentPicker, onDismiss: { addingAfterLoopFrom = nil
            choosingRoleForStep = nil
        }) {
            AgentWorkflowRolePicker(roles: draft.agents) { role in
                guard !importing else { return }
                if let choosingRoleForStep, let index = draft.nodes.firstIndex(where: { $0.id == choosingRoleForStep }) {
                    draft.nodes[index].agentInstanceID = role.id
                } else {
                    addNode(.init(name: AgentWorkflowWire.boundedName("\(role.name) task"), agentInstanceID: role.id, initialTask: draft.nodes.isEmpty ? .textAndAttachments : .omit), afterLoopFrom: addingAfterLoopFrom)
                }
            }
        }
        .sheet(item: $autoCreatingRole) { role in
            let editorHomes: [UUID: String] = endpoint.hostHomeDirectory.map { [draft.hostID: $0] } ?? [:]
            let lockedByHost = AgentWorkflowCandidatePriority.referenceDirectoriesByHostID(
                definition: draft,
                instances: instances,
                directoryCheck: directoryCheck,
                excludingRoleID: role.id,
                homeDirectory: endpoint.hostHomeDirectory,
                homeDirectoriesByHostID: editorHomes
            ).mapValues(\.normalized)
            AgentWorkflowAutoCreateRoleView(
                endpoint: endpoint,
                hostID: draft.hostID,
                role: role,
                initial: draft.launchSpec(for: role.id),
                workflowWorkingDirectory: trimmedDraft.workingDirectory,
                roomID: nil,
                availableForkRoles: forkRoleOptions(excluding: role.id),
                availableForkAgents: instances,
                lockedWorkingDirectoryByHostID: lockedByHost,
                homeDirectoriesByHostID: editorHomes,
                followedWorkingDirectory: followedWorkingDirectory(for: role.id, targetHostID: draft.hostID),
                followedWorkingDirectoryForHost: { targetHostID in
                    followedWorkingDirectory(for: role.id, targetHostID: targetHostID)
                }
            ) { spec in
                guard !importing else { return }
                if creatingRoleID == role.id {
                    createdAgent = nil
                    creatingRoleID = nil
                }
                explicitSelectedAgentIDsByRoleID.removeValue(forKey: role.id)
                draft.setLaunchSpec(spec, for: role.id)
            }
        }
        .sheet(item: $choosingRoleAgent) { role in
            AgentWorkflowAgentPicker(
                instances: instances,
                definition: draft,
                purpose: .role(role.id),
                occupancy: occupancy,
                checkingOccupancy: refreshingOccupancy,
                sessions: launchCatalog?.sessions ?? [],
                sessionDirectories: sessionDirectories,
                homeDirectory: endpoint.hostHomeDirectory,
                explicitSelectedAgentID: explicitSelectedAgentIDsByRoleID[role.id],
                recentRuns: recentWorkflowRuns,
                isPopover: false,
                refreshing: refreshing,
                error: agentError,
                refresh: {
                    occupancyHydrationRoleID = role.id
                    occupancyRefreshRequest += 1
                    await refreshInstances()
                },
                onAutoCreate: {
                    guard !importing else { return }
                    autoCreatingRole = role
                },
                onNewAgent: createAgent == nil ? nil : {
                    guard createdAgent == nil, !importing else { return }
                    creatingRoleID = role.id
                    showingCreation = true
                }
            ) { instance in
                guard !importing else { return }
                if creatingRoleID == role.id {
                    createdAgent = nil
                    creatingRoleID = nil
                }
                explicitSelectedAgentIDsByRoleID[role.id] = instance.agentID
                draft.bind(instance.target, to: role.id)
            }
        }
        .task(id: "\(showingAgents || choosingRoleAgent != nil):\(choosingRoleAgent?.id.uuidString ?? ""):\(!draft.agents.isEmpty):\(occupancyRefreshRequest)") {
            guard showingAgents || choosingRoleAgent != nil, !draft.agents.isEmpty else { return }
            await refreshOccupancy()
        }
        .task(id: needsSessionDirectories) {
            guard needsSessionDirectories else { return }
            await refreshSessionDirectories()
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

    private var isNameEmpty: Bool {
        draft.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var trimmedDraft: AgentWorkflowDefinition {
        var copy = draft.normalizingWorkingDirectoryForSave().definition
        copy.name = draft.name.trimmingCharacters(in: .whitespacesAndNewlines)
        return copy
    }

    private var directoryCheck: AgentWorkflowDirectoryCheck {
        AgentWorkflowDirectoryCheck.evaluate(
            definition: trimmedDraft,
            instances: instances,
            sessionDirectories: sessionDirectories,
            homeDirectory: endpoint.hostHomeDirectory
        )
    }

    private var needsSessionDirectories: Bool {
        trimmedDraft.agentInstanceIDs.contains { roleID in
            guard let spec = trimmedDraft.launchSpec(for: roleID) else { return false }
            return spec.workingDirectory?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false
                && trimmedDraft.normalizedWorkingDirectoryInput == nil
                && (spec.destination == .existingRoom || spec.destination == .followBoundRole)
        }
    }

    private var quickTargetDirectoryChoices: [(roleID: UUID, roleName: String, directory: String)] {
        let currentNorm = trimmedDraft.normalizedWorkingDirectoryInput.map {
            AgentWorkflowDirectoryPath.normalize($0, homeDirectory: endpoint.hostHomeDirectory)
        }
        var seen: Set<String> = []
        var choices: [(roleID: UUID, roleName: String, directory: String)] = []
        for role in draft.agents {
            guard let bound = draft.instance(for: role.id, in: instances) else { continue }
            let dir = bound.workingDirectory.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !dir.isEmpty else { continue }
            let norm = AgentWorkflowDirectoryPath.normalize(dir, homeDirectory: endpoint.hostHomeDirectory)
            guard norm != currentNorm, seen.insert(norm).inserted else { continue }
            choices.append((role.id, role.name, dir))
            if choices.count >= 3 {
                break
            }
        }
        return choices
    }

    private func launchWorkingDirectory(for roleID: UUID?) -> String? {
        AgentWorkflowModelSettings.resolvedLaunchWorkingDirectory(
            for: roleID,
            in: trimmedDraft,
            instances: instances,
            sessionDirectories: sessionDirectories
        )
    }

    private func followedWorkingDirectory(for roleID: UUID, targetHostID: UUID? = nil) -> String? {
        AgentWorkflowModelSettings.followedWorkingDirectory(
            for: roleID,
            in: trimmedDraft,
            instances: instances,
            sessionDirectories: sessionDirectories,
            targetHostID: targetHostID
        )
    }

    private func refreshSessionDirectories() async {
        do {
            let response = try await endpoint.request(.launchCatalog(pluginID: nil, providerID: nil, refresh: false), hostID: draft.hostID)
            try Task.checkCancellation()
            launchCatalog = response.launchCatalog
            var map: [AgentWorkflowSessionReference: String] = [:]
            for session in response.launchCatalog?.sessions ?? [] {
                let ref = AgentWorkflowSessionReference(session.identity)
                if map[ref] == nil {
                    map[ref] = session.directory
                }
            }
            sessionDirectories = map
        } catch {
            // Optional room directory resolution falls back to Host validation on start.
        }
    }

    private var validationIssue: String? {
        if isNameEmpty {
            return "Enter a workflow name before saving."
        }
        if draft.nodes.contains(where: { $0.kind == .agent && $0.agentInstanceID == nil }) {
            return "Choose a role for each Agent step before saving."
        }
        do { try AgentWorkflowWire.validate(trimmedDraft)
            return nil
        } catch { return error.localizedDescription }
    }

    private func lockedDirectoryForNewAgent(excluding roleID: UUID?) -> (normalized: String, raw: String?)? {
        let editorHomes: [UUID: String] = endpoint.hostHomeDirectory.map { [draft.hostID: $0] } ?? [:]
        return AgentWorkflowCandidatePriority.referenceDirectoriesByHostID(
            definition: draft,
            instances: instances,
            directoryCheck: directoryCheck,
            excludingRoleID: roleID,
            homeDirectory: endpoint.hostHomeDirectory,
            homeDirectoriesByHostID: editorHomes
        )[draft.hostID]
    }

    private func forkRoleOptions(excluding roleID: UUID) -> [AgentWorkflowAutoCreateRoleView.ForkRoleOption] {
        draft.agents.compactMap { candidate in
            guard candidate.id != roleID else { return nil }
            let liveInstance = draft.instance(for: candidate.id, in: instances)
            let spec = draft.launchSpec(for: candidate.id)
            let pluginID = spec?.pluginID ?? liveInstance?.pluginID
            let hostID = spec?.hostID
                ?? draft.agentTargets?[candidate.id]?.hostID
                ?? liveInstance?.hostID
                ?? draft.hostID
            let workingDirectory = liveInstance?.workingDirectory
                ?? spec?.workingDirectory
                ?? spec?.session.flatMap { sessionDirectories[$0] }
            return .init(
                id: candidate.id,
                name: candidate.name,
                pluginID: pluginID,
                hostID: hostID,
                workingDirectory: workingDirectory
            )
        }
    }

    private var inputSummary: String {
        let text = draft.initialInput.text.trimmingCharacters(in: .whitespacesAndNewlines)
        let images = draft.initialInput.attachmentIDs.count
        if text.isEmpty, images == 0 {
            return "Optional · set the task when starting a run."
        }
        return text.isEmpty ? "Images attached." : text
    }

    private var advancedOptionsSummary: String {
        var parts: [String] = []
        if let dir = trimmedDraft.workingDirectory {
            parts.append("Target: \(AgentWorkflowDirectoryPath.boundedForDisplay(dir, maxUTF8Bytes: 48))")
        }
        if let tags = draft.tags, !tags.isEmpty {
            parts.append(tags.joined(separator: ", "))
        }
        if draft.notifyOnAgentCompletion == true {
            parts.append("Per-Agent notifications on")
        }
        return parts.isEmpty ? "Target folder, tags, per-Agent notifications" : parts.joined(separator: " · ")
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
        let agent = node.agentInstanceID.map(agentName) ?? (node.kind != .agent ? node.kind.stepTitle : "Choose a role")
        let upstream = draft.upstream(of: node.id).map { stepTitle($0) }
        return VStack(alignment: .leading, spacing: 4) {
            Text(stepTitle(node)).font(.headline)
            Text(agent + " · " + (node.id == draft.entryNodeID ? "Starts here" : upstream.isEmpty ? "No upstream steps" : "After " + upstream.joined(separator: ", ")))
                .font(.caption).foregroundStyle(.secondary).lineLimit(2)
            if let selection = node.modelSelection {
                Text(selection.model + (selection.effort.map { " · \($0)" } ?? ""))
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
            } else if let spec = draft.launchSpec(for: node.agentInstanceID) {
                Text("Auto-create · \(spec.summaryText)")
                    .font(.caption).foregroundStyle(.blue).lineLimit(1)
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
        draft.agents.first { $0.id == id }?.name ?? "Choose a role"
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
        if let node = draft.nodes.first(where: { $0.id == nodeID }), node.kind == .approval, draft.nodes.contains(where: { $0.approvalID == nodeID }) {
            error = "Remove the protected action before removing its approval."
            return
        }
        if expandedStepID == nodeID {
            expandedStepID = nil
        }
        if let exit = draft.loopExit, exit.source == nodeID || exit.target == nodeID {
            draft.loop?.exitNodeID = nil
            draft.loop?.reentrySourceNodeID = nil
            draft.loop?.reentryTargetNodeID = nil
        }
        if draft.loop?.reentrySourceNodeID == nodeID || draft.loop?.reentryTargetNodeID == nodeID {
            draft.loop?.reentrySourceNodeID = nil
            draft.loop?.reentryTargetNodeID = nil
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
        refreshGeneration &+= 1
        let generation = refreshGeneration
        refreshing = true
        defer {
            if refreshGeneration == generation {
                refreshing = false
            }
        }
        do {
            let values: [AgentWorkflowInstance]
            if let readInstances {
                values = try await readInstances(useCached)
            } else {
                values = try await endpoint.instances(hostID: draft.hostID)
            }
            try Task.checkCancellation()
            guard refreshGeneration == generation else { return }
            instances = values
            loadedInstances = true
            // Legacy instance IDs may need the directory that was still loading when editing began.
            for id in legacyRoleIDs where draft.agents.contains(where: { $0.id == id }) {
                guard let target = values.first(where: { $0.id == id })?.target else { continue }
                if draft.agentTargets?[id] == nil {
                    draft.agentTargets = draft.agentTargets ?? [:]
                    draft.agentTargets?[id] = target
                }
                legacyRoleIDs.remove(id)
            }
            draft = draft.resolvingAgents(in: values)
            draft.migrateToRoles(from: values)
            if let target = createdAgent, let instance = values.first(where: { target.matches($0) }) {
                if let locked = lockedDirectoryForNewAgent(excluding: creatingRoleID) {
                    let liveNorm = AgentWorkflowDirectoryPath.normalize(
                        instance.workingDirectory,
                        homeDirectory: endpoint.hostHomeDirectory
                    )
                    if liveNorm.isEmpty || liveNorm != locked.normalized {
                        let display = AgentWorkflowDirectoryPath.boundedForDisplay(
                            locked.raw ?? locked.normalized,
                            maxUTF8Bytes: 120
                        )
                        creatingRoleID = nil
                        createdAgent = nil
                        agentError = "\(instance.displayName) is in a different working directory than '\(display)' and was not bound. Clear existing roles first or choose an Agent in '\(display)'."
                        return
                    }
                }
                draft.creationSession = AgentWorkflowSessionReference(instance.workspacePane)
                if let creatingRoleID, draft.agents.contains(where: { $0.id == creatingRoleID }) {
                    explicitSelectedAgentIDsByRoleID[creatingRoleID] = instance.agentID
                    draft.bind(instance.target, to: creatingRoleID)
                }
                creatingRoleID = nil
                createdAgent = nil
            }
            agentError = nil
        } catch {
            guard !Task.isCancelled, refreshGeneration == generation else { return }
            agentError = error.localizedDescription
        }
    }

    private func refreshOccupancy() async {
        occupancyGeneration += 1
        let generation = occupancyGeneration
        let targetRoleID = occupancyHydrationRoleID ?? choosingRoleAgent?.id
        refreshingOccupancy = true
        defer {
            if occupancyGeneration == generation {
                refreshingOccupancy = false
            }
        }
        do {
            let runs = try await endpoint.runs(hostID: draft.hostID)
            try Task.checkCancellation()
            guard occupancyGeneration == generation else { return }
            let freshOccupancy = AgentWorkflowOccupancy(runs: runs)
            occupancy = freshOccupancy
            let existingHydratedByRunID = Dictionary(
                recentWorkflowRuns.compactMap { run in
                    run.roleAgentIDs.isEmpty ? nil : (run.runID, run.roleAgentIDs)
                },
                uniquingKeysWith: { first, _ in first }
            )
            let baseline = AgentWorkflowRecentRunLoader.allBaselineRuns(from: runs).map { run in
                guard let existing = existingHydratedByRunID[run.runID] else { return run }
                return AgentWorkflowRecentRun(
                    runID: run.runID,
                    definitionID: run.definitionID,
                    createdAt: run.createdAt,
                    agentIDs: run.agentIDs,
                    roleAgentIDs: existing
                )
            }
            recentWorkflowRuns = baseline
            if freshOccupancy.isKnown {
                let activeRoles = AgentWorkflowRoleMatcher.activeRoles(in: draft)
                let otherBoundActiveAgentIDs = Set(
                    activeRoles
                        .filter { $0.id != targetRoleID }
                        .compactMap { other -> AgentID? in
                            draft.agentTargets?[other.id]?.agentID
                                ?? draft.instance(for: other.id, in: instances)?.agentID
                        }
                )
                guard !otherBoundActiveAgentIDs.isEmpty else { return }
                let peerRoleCount = max(0, activeRoles.count - 1)
                let hydrated = try await AgentWorkflowRecentRunLoader.load(
                    for: draft,
                    runs: runs,
                    instances: instances,
                    occupancy: freshOccupancy,
                    anchorAgentIDs: otherBoundActiveAgentIDs,
                    excludedCandidateAgentIDs: otherBoundActiveAgentIDs,
                    peerRoleCount: peerRoleCount,
                    sleep: { duration in try await Task.sleep(for: duration) },
                    fetchRunDefinition: { [endpoint, hostID = draft.hostID] runID in
                        try await endpoint.request(.runDefinition(runID), hostID: hostID).definition
                    }
                )
                try Task.checkCancellation()
                guard occupancyGeneration == generation else { return }
                let hydratedByRunID = Dictionary(
                    hydrated.map { ($0.runID, $0) },
                    uniquingKeysWith: { first, _ in first }
                )
                recentWorkflowRuns = baseline.map { run in
                    if let updated = hydratedByRunID[run.runID], !updated.roleAgentIDs.isEmpty {
                        return updated
                    }
                    return run
                }
            }
        } catch is CancellationError {
            return
        } catch {
            if !Task.isCancelled, occupancyGeneration == generation {
                occupancy = .unknown
                recentWorkflowRuns = []
            }
        }
    }

    @ViewBuilder private var awaitingNewAgentNotice: some View {
        Text("Waiting for the new Agent to appear before saving. Complete any setup in its terminal, refresh Agents, or choose another Agent.")
            .font(.caption).foregroundStyle(.orange)
            .accessibilityIdentifier("workflow-editor-awaiting-new-agent")
        Button("Choose another Agent") {
            createdAgent = nil
            creatingRoleID = nil
        }
        .buttonStyle(.borderless)
        .disabled(saving || importing)
        .accessibilityIdentifier("workflow-editor-cancel-new-agent")
    }

    private func save(start: Bool = false) {
        guard !saving, !importing, createdAgent == nil, validationIssue == nil else { return }
        let payload = trimmedDraft
        let clearWorkingDirectory: Bool? = (payload.workingDirectory == nil && initialHadWorkingDirectory && endpoint.supportsDirectoryGuard) ? true : nil
        saving = true
        Task {
            defer { saving = false }
            do {
                let response = try await endpoint.request(
                    .save(payload, expectedRevision: expectedRevision, clearWorkingDirectory: clearWorkingDirectory),
                    hostID: payload.hostID
                )
                if start {
                    guard let saved = response.definition, saved.id == payload.id else {
                        throw AgentWorkflowError("The Host did not confirm the saved revision. Check the configuration before starting.")
                    }
                    onStart?(.init(saved))
                }
                let originals = payload.attachmentIDs.compactMap { attachments[$0]?.conversion?.sourceID }
                let unused = importedIDs.subtracting(payload.attachmentIDs.union(originals))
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
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var steps: [AgentWorkflowNode] = []
    var stepID: UUID?
    var move: ((Int) -> Void)?

    func makeBody(configuration: Configuration) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Button {
                    CtrlxMotion.withAnimation(.snappy, reduceMotion: reduceMotion) {
                        configuration.isExpanded.toggle()
                    }
                } label: {
                    HStack(spacing: 8) {
                        Symbols.chevronRight.image
                            .font(.caption).foregroundStyle(.secondary)
                            .rotationEffect(.degrees(configuration.isExpanded ? 90 : 0))
                            .accessibilityHidden(true)
                        configuration.label
                        Spacer(minLength: 0)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    #if os(iOS)
                        .frame(minHeight: 40)
                    #endif
                        .multilineTextAlignment(.leading)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.ctrlxPressable(pressedScale: 0.99))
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
                    Button(role: .destructive, action: remove) {
                        Label("Remove step", symbol: .trash)
                            .labelStyle(.iconOnly)
                        #if os(iOS)
                            .frame(minWidth: 44, minHeight: 44)
                        #endif
                    }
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
    var badgeColor: Color {
        switch self {
        case .ready: .green
        case .busy: .blue
        case .draft: .orange
        case .awaitingHuman: .orange
        case .unavailable: .red
        }
    }
}
