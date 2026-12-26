import CtrlxNetworking
import SwiftUI

@MainActor
public struct AgentWorkflowsView: View {
    private let endpoints: () -> [AgentWorkflowEndpoint]
    private let openAgent: (String, AgentWorkflowInstance) -> Void
    private let createAgent: ((String, UUID) async throws -> AgentWorkflowAgentCreation)?
    private let close: (() -> Void)?
    private let navigation: AgentWorkflowNavigation
    private let usesSplitView: Bool
    private let openAllWorkflows: ((String) -> Void)?

    public init(
        endpoints: @escaping () -> [AgentWorkflowEndpoint],
        openAgent: @escaping (String, AgentWorkflowInstance) -> Void,
        createAgent: ((String, UUID) async throws -> AgentWorkflowAgentCreation)? = nil,
        close: (() -> Void)? = nil,
        navigation: AgentWorkflowNavigation = .init(),
        usesSplitView: Bool = false,
        openAllWorkflows: ((String) -> Void)? = nil
    ) {
        self.endpoints = endpoints
        self.openAgent = openAgent
        self.createAgent = createAgent
        self.close = close
        self.navigation = navigation
        self.usesSplitView = usesSplitView
        self.openAllWorkflows = openAllWorkflows
    }

    public var body: some View {
        Group {
            if usesSplitView {
                splitViewBody
            } else {
                stackBody
            }
        }
        .accessibilityIdentifier("agent-workflows")
    }

    private var stackBody: some View {
        @Bindable var navigation = navigation
        return NavigationStack(path: $navigation.path) {
            List {
                Section {
                    ForEach(endpoints()) { endpoint in
                        NavigationLink(value: AgentWorkflowNavigation.Destination.host(endpoint.id)) {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(endpoint.name)
                                Text(hostStatusLabel(for: endpoint))
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        .accessibilityIdentifier("workflow-open-host-\(endpoint.id)")
                        .listRowBackground(endpoint.id == "local" ? Color.accentColor.opacity(0.08) : nil)
                    }
                    if endpoints().isEmpty {
                        Text("Pair a Host to create a workflow.").foregroundStyle(.secondary)
                    }
                } header: {
                    Text("Hosts")
                } footer: {
                    Text("Each workflow runs on one Host. It continues when this Viewer disconnects.")
                }
            }
            .navigationTitle("Workflows")
            .navigationDestination(for: AgentWorkflowNavigation.Destination.self) { destination in
                if let endpoint = endpoints().first(where: { $0.id == destination.route }) {
                    let open: (AgentWorkflowInstance) -> Void = { instance in
                        openAgent(endpoint.id, instance)
                    }
                    let create = createAgent.map { action in { hostID in try await action(endpoint.id, hostID) } }
                    switch destination {
                    case .host:
                        AgentWorkflowHostView(endpoint: endpoint, createAgent: create, navigation: navigation, openAgent: open)
                            .id(endpoint.id)
                    case let .configuration(_, hostID, id):
                        AgentWorkflowConfigurationView(endpoint: endpoint, hostID: hostID, definitionID: id, openAgent: open, createAgent: create, navigation: navigation)
                    case let .run(_, hostID, id):
                        AgentWorkflowRunView(endpoint: endpoint, hostID: hostID, runID: id, openAgent: open, navigation: navigation, createAgent: create)
                    case let .agent(_, pane):
                        AgentWorkflowAgentListView(
                            endpoint: endpoint,
                            pane: pane,
                            navigation: navigation,
                            openAgent: open,
                            createAgent: create,
                            openAllWorkflows: openAllWorkflows.map { action in { action(endpoint.id) } }
                        )
                    }
                } else {
                    ContentUnavailableView("Host unavailable", image: Symbols.exclamationmarkTriangle.rawValue)
                }
            }
        }
        .toolbar {
            if let close {
                ToolbarItem(placement: .confirmationAction) {
                    Button(action: close) { Label("Close", symbol: .xmark) }
                        .help("Close workflows")
                        .accessibilityIdentifier("workflow-close")
                }
            }
        }
    }

    private var splitViewBody: some View {
        let available = endpoints()
        let selectedRoute = resolvedSplitHostRoute(in: available)
        let activeEndpoint = available.first { $0.id == selectedRoute }
        let detail = resolvedSplitDetail(for: selectedRoute)
        return NavigationSplitView {
            VStack(spacing: 0) {
                if available.count > 1, let selectedRoute {
                    HStack(spacing: 8) {
                        Picker("Host", selection: Binding(
                            get: { selectedRoute },
                            set: { newRoute in
                                guard newRoute != selectedRoute else { return }
                                navigation.path = [.host(newRoute)]
                            }
                        )) {
                            ForEach(available) { endpoint in
                                Text("\(endpoint.name) · \(hostStatusShortLabel(for: endpoint))").tag(endpoint.id)
                            }
                        }
                        .labelsHidden()
                        .pickerStyle(.menu)
                        .accessibilityIdentifier("workflow-split-host-picker")
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    Divider()
                }
                if let activeEndpoint {
                    let open: (AgentWorkflowInstance) -> Void = { instance in
                        openAgent(activeEndpoint.id, instance)
                    }
                    let create = createAgent.map { action in { hostID in try await action(activeEndpoint.id, hostID) } }
                    AgentWorkflowHostView(
                        endpoint: activeEndpoint,
                        createAgent: create,
                        navigation: navigation,
                        openAgent: open,
                        selectionMode: .splitDetail(selected: detail)
                    )
                    .id(activeEndpoint.id)
                } else {
                    ContentUnavailableView(
                        "No Host Available",
                        symbol: .laptopcomputer,
                        description: "Pair a Host to create and monitor workflows."
                    )
                }
            }
            .navigationSplitViewColumnWidth(min: 280, ideal: 340, max: 440)
        } detail: {
            NavigationStack {
                if let detail, let endpoint = available.first(where: { $0.id == detail.route }) {
                    let open: (AgentWorkflowInstance) -> Void = { instance in
                        openAgent(endpoint.id, instance)
                    }
                    let create = createAgent.map { action in { hostID in try await action(endpoint.id, hostID) } }
                    switch detail {
                    case .host:
                        splitEmptyDetail
                    case let .configuration(_, hostID, id):
                        AgentWorkflowConfigurationView(
                            endpoint: endpoint,
                            hostID: hostID,
                            definitionID: id,
                            openAgent: open,
                            createAgent: create,
                            navigation: navigation,
                            onDeleted: {
                                if navigation.path.last == .configuration(route: endpoint.id, hostID: hostID, id: id) {
                                    navigation.path = [.host(endpoint.id)]
                                }
                            }
                        )
                    case let .run(_, hostID, id):
                        AgentWorkflowRunView(
                            endpoint: endpoint,
                            hostID: hostID,
                            runID: id,
                            openAgent: open,
                            navigation: navigation,
                            createAgent: create,
                            onDeleted: {
                                if navigation.path.last == .run(route: endpoint.id, hostID: hostID, id: id) {
                                    navigation.path = [.host(endpoint.id)]
                                }
                            }
                        )
                    case let .agent(_, pane):
                        AgentWorkflowAgentListView(
                            endpoint: endpoint,
                            pane: pane,
                            navigation: navigation,
                            openAgent: open,
                            createAgent: create,
                            openAllWorkflows: { navigation.path = [.host(endpoint.id)] }
                        )
                    }
                } else {
                    splitEmptyDetail
                }
            }
            .id(detail)
        }
        .toolbar {
            if let close {
                ToolbarItem(placement: .confirmationAction) {
                    Button(action: close) { Label("Close", symbol: .xmark) }
                        .help("Close workflows")
                        .accessibilityIdentifier("workflow-close")
                }
            }
        }
    }

    private var splitEmptyDetail: some View {
        ContentUnavailableView(
            "Select a workflow or run",
            symbol: .flowchart,
            description: "Choose an active run or saved workflow from the sidebar, or click + to start from a template."
        )
        .accessibilityIdentifier("workflow-split-empty")
    }

    private func resolvedSplitHostRoute(in available: [AgentWorkflowEndpoint]) -> String? {
        if let route = navigation.path.first?.route, available.contains(where: { $0.id == route }) {
            return route
        }
        return available.first(where: \.isConnected)?.id ?? available.first?.id
    }

    private func resolvedSplitDetail(for selectedRoute: String?) -> AgentWorkflowNavigation.Destination? {
        guard let selectedRoute, let last = navigation.path.last, last.route == selectedRoute else { return nil }
        switch last {
        case .host: return nil
        case .configuration,
             .run,
             .agent: return last
        }
    }

    private func hostStatusLabel(for endpoint: AgentWorkflowEndpoint) -> String {
        endpoint.isReady ? (endpoint.isSupported ? "Available" : "Update Host to use workflows") : (endpoint.isConnected ? "Loading Host information…" : "Offline")
    }

    private func hostStatusShortLabel(for endpoint: AgentWorkflowEndpoint) -> String {
        endpoint.isReady ? (endpoint.isSupported ? "Online" : "Update needed") : (endpoint.isConnected ? "Connecting" : "Offline")
    }
}

@MainActor
struct AgentWorkflowListLink<Content: View>: View {
    let destination: AgentWorkflowNavigation.Destination
    let navigation: AgentWorkflowNavigation
    var replacesDetail = false
    @ViewBuilder let content: Content

    var body: some View {
        if replacesDetail {
            Button {
                navigation.path = [.host(destination.route), destination]
            } label: { content }
                .buttonStyle(.plain)
        } else {
            #if os(macOS)
                // List can retain a NavigationLink's selection after going back.
                // Each click should push, even when it targets the same row again.
                Button {
                    guard navigation.path.last != destination else { return }
                    navigation.path.append(destination)
                } label: { content }
                    .buttonStyle(.plain)
            #else
                NavigationLink(value: destination) { content }
            #endif
        }
    }
}

@MainActor
private struct AgentWorkflowHostView: View {
    enum SelectionMode: Equatable {
        case stack
        case splitDetail(selected: AgentWorkflowNavigation.Destination?)

        var isSplit: Bool {
            if case .splitDetail = self {
                return true
            }
            return false
        }

        var selectedDestination: AgentWorkflowNavigation.Destination? {
            if case let .splitDetail(selected) = self {
                return selected
            }
            return nil
        }
    }

    private struct EditorDraft: Identifiable {
        let id = UUID()
        let definition: AgentWorkflowDefinition
        let scenario: AgentWorkflowScenario?
        let isBlank: Bool
        let expandRoles: Bool
    }

    private struct StartRequest: Identifiable {
        let id = UUID()
        let definitionID: UUID
        let expectedRevision: Int?
        var sourceRunID: UUID?
    }

    private static let featuredScenarios: [AgentWorkflowScenario] = [.bugfix, .feature, .codeReview]

    let endpoint: AgentWorkflowEndpoint
    let createAgent: ((UUID) async throws -> AgentWorkflowAgentCreation)?
    @Environment(\.scenePhase) private var scenePhase
    let navigation: AgentWorkflowNavigation
    let openAgent: (AgentWorkflowInstance) -> Void
    var selectionMode: SelectionMode = .stack
    @State private var searchQuery = ""
    @State private var showingHistory = true
    @State private var showingNewWorkflowPicker = false
    @State private var savedForStart: StartRequest?
    @State private var starting: StartRequest?
    @State private var configurations: (hostID: UUID, items: [AgentWorkflowDefinitionSummary])?
    @State private var runs: [AgentWorkflowRunSummary]?
    @State private var editing: EditorDraft?
    @State private var error: String?
    @State private var loading = false
    @State private var pendingDeletion: AgentWorkflowRunSummary?
    @State private var confirmingDelete = false
    @State private var deleting = false
    @State private var duplicating = false

    private var filteredDefinitions: [AgentWorkflowDefinitionSummary] {
        let query = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        return (configurations?.items ?? []).filter { definition in
            query.isEmpty
                || definition.name.localizedStandardContains(query)
                || (definition.tags ?? []).contains { $0.localizedStandardContains(query) }
        }
    }

    private var activeRuns: [AgentWorkflowRunSummary] {
        (runs ?? [])
            .filter { !$0.status.isTerminal }
            .sorted { lhs, rhs in
                let leftRank = Self.activePriorityRank(lhs)
                let rightRank = Self.activePriorityRank(rhs)
                if leftRank != rightRank {
                    return leftRank < rightRank
                }
                return lhs.createdAt > rhs.createdAt
            }
    }

    private var historyRuns: [AgentWorkflowRunSummary] {
        (runs ?? [])
            .filter { $0.status.isTerminal }
            .sorted { $0.createdAt > $1.createdAt }
    }

    private var attentionRunCount: Int {
        activeRuns.count { $0.pendingApprovalID != nil || $0.awaitingStepCompletion == true || $0.stalledStep == true || $0.status == .paused }
    }

    private static func activePriorityRank(_ run: AgentWorkflowRunSummary) -> Int {
        if run.pendingApprovalID != nil {
            return 0
        }
        if [.running, .finishing].contains(run.status), run.awaitingStepCompletion == true || run.stalledStep == true {
            return 1
        }
        if run.status == .paused {
            return 2
        }
        return 3
    }

    private func definitionLabel(_ definition: AgentWorkflowDefinitionSummary) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(definition.name)
            Text("\(definition.nodeCount) steps").font(.caption).foregroundStyle(.secondary)
            if let tags = definition.tags, !tags.isEmpty {
                Text(tags.joined(separator: " · ")).font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private func runStatusLabel(_ run: AgentWorkflowRunSummary) -> some View {
        let needsApproval = run.pendingApprovalID != nil
        let awaitingReply = run.status == .running && run.awaitingStepCompletion == true
        let stalled = [.running, .finishing].contains(run.status) && run.stalledStep == true
        let waitingOnBackground = [.running, .finishing].contains(run.status) && run.waitingForBackgroundWork == true
        let (symbol, color, title): (Symbols, Color, String) = if needsApproval {
            (.shield, .orange, "Needs approval")
        } else if awaitingReply {
            (.bubbleLeftAndExclamationmarkBubbleRight, .orange, "Waiting for reply")
        } else if stalled {
            (.exclamationmarkTriangle, .orange, "May be stuck")
        } else if waitingOnBackground {
            (.hourglass, .blue, "Waiting on background")
        } else {
            switch run.status {
            case .running: (.playFill, .blue, run.status.title)
            case .paused: (.pause, .orange, run.status.title)
            case .finishing: (.hourglass, .blue, run.status.title)
            case .completed: (.checkmarkCircle, .green, run.status.title)
            case .ended: (.stopFill, .secondary, run.status.title)
            }
        }
        let highlighted = needsApproval || awaitingReply || stalled || run.status == .paused
        return HStack(spacing: 6) {
            symbol.image
                .frame(minWidth: 12)
                .foregroundStyle(color.opacity(0.9))
                .accessibilityHidden(true)
            Text("\(title) · round \(run.round)")
        }
        .font(.caption)
        .foregroundStyle(highlighted ? color : .secondary)
    }

    private func runAgentsLabel(_ run: AgentWorkflowRunSummary) -> some View {
        let title: String
        if let names = run.agentNames {
            title = names.isEmpty ? "Content only" : "Agents: \(names.joined(separator: " · "))"
        } else {
            title = "Agents unavailable"
        }
        return Text(title).font(.caption).foregroundStyle(.secondary).lineLimit(2).help(title)
    }

    private func runRow(_ run: AgentWorkflowRunSummary, hostID: UUID, allowRerun: Bool) -> some View {
        let destination = AgentWorkflowNavigation.Destination.run(route: endpoint.id, hostID: hostID, id: run.id)
        let isSelected = selectionMode.selectedDestination == destination
        let canRerun = allowRerun && (configurations?.items.contains { $0.id == run.definitionID } == true)
        return HStack {
            AgentWorkflowListLink(destination: destination, navigation: navigation, replacesDetail: selectionMode.isSplit) {
                Group {
                    if selectionMode.isSplit {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(run.name)
                            runStatusLabel(run)
                            runAgentsLabel(run)
                            if endpoint.isConnected, let retry = run.automaticRetry {
                                AgentWorkflowRetryLabel(status: retry).font(.caption)
                            }
                            if let issue = run.issue {
                                Text(issue).font(.caption).foregroundStyle(.orange).lineLimit(2)
                            }
                            if let task = run.initialTaskPreview, !task.isEmpty {
                                Text(verbatim: task)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(2)
                                    .truncationMode(.tail)
                                    .help(task)
                            }
                        }
                    } else {
                        HStack(alignment: .top, spacing: 16) {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(run.name)
                                runStatusLabel(run)
                                runAgentsLabel(run)
                                if endpoint.isConnected, let retry = run.automaticRetry {
                                    AgentWorkflowRetryLabel(status: retry).font(.caption)
                                }
                                if let issue = run.issue {
                                    Text(issue).font(.caption).foregroundStyle(.orange).lineLimit(2)
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            if let task = run.initialTaskPreview, !task.isEmpty {
                                Text(verbatim: task)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(3)
                                    .truncationMode(.tail)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .help(task)
                            }
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
                .contentShape(Rectangle())
            }
            .accessibilityIdentifier("workflow-open-run-\(run.id)")
            if canRerun {
                Button {
                    starting = StartRequest(definitionID: run.definitionID, expectedRevision: nil, sourceRunID: run.id)
                } label: { Label("Run again", symbol: .arrowClockwise).labelStyle(.iconOnly) }
                    .buttonStyle(.borderless)
                    .disabled(duplicating || deleting || !endpoint.isConnected)
                    .help("Run again")
                    .accessibilityIdentifier("workflow-rerun-\(run.id)")
            }
            if run.status.isTerminal {
                deleteButton(run).labelStyle(.iconOnly).buttonStyle(.borderless)
                    .help("Delete run")
                    .accessibilityIdentifier("workflow-delete-run-\(run.id)")
            }
        }
        .listRowBackground(isSelected ? Color.accentColor.opacity(0.14) : nil)
        .contextMenu {
            if canRerun {
                Button {
                    starting = StartRequest(definitionID: run.definitionID, expectedRevision: nil, sourceRunID: run.id)
                } label: { Label("Run again", symbol: .arrowClockwise) }
                    .disabled(duplicating || deleting || !endpoint.isConnected)
            }
            if run.status.isTerminal {
                deleteButton(run)
            }
        }
        .swipeActions(allowsFullSwipe: false) {
            if run.status.isTerminal {
                deleteButton(run)
            }
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            if selectionMode.isSplit {
                HStack(spacing: 8) {
                    Text(endpoint.name)
                        .font(.headline)
                        .lineLimit(1)
                    Spacer()
                    Button {
                        guard configurations?.hostID != nil else { return }
                        showingNewWorkflowPicker = true
                    } label: {
                        Label("New workflow", symbol: .plus).labelStyle(.iconOnly)
                    }
                    .buttonStyle(.borderless)
                    .disabled(configurations == nil || duplicating || !endpoint.isConnected || !endpoint.isSupported)
                    .help("New workflow")
                    .accessibilityIdentifier("workflow-new-button")
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                Divider()
            }
            List {
                if let configurations {
                    if !activeRuns.isEmpty {
                        Section(attentionRunCount > 0 ? "Needs attention & active · \(activeRuns.count)" : "Active · \(activeRuns.count)") {
                            ForEach(activeRuns) { run in
                                runRow(run, hostID: configurations.hostID, allowRerun: false)
                            }
                        }
                    }
                    Section("Configurations") {
                        if !configurations.items.isEmpty {
                            TextField("Search by name or tag", text: $searchQuery)
                                .accessibilityIdentifier("workflow-search-configurations")
                        }
                        ForEach(filteredDefinitions) { definition in
                            let destination = AgentWorkflowNavigation.Destination.configuration(route: endpoint.id, hostID: configurations.hostID, id: definition.id)
                            let isSelected = selectionMode.selectedDestination == destination
                            HStack {
                                AgentWorkflowListLink(destination: destination, navigation: navigation, replacesDetail: selectionMode.isSplit) {
                                    definitionLabel(definition)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                        .contentShape(Rectangle())
                                }
                                .accessibilityIdentifier("workflow-open-configuration-\(definition.id)")
                                Button {
                                    starting = StartRequest(definitionID: definition.id, expectedRevision: definition.revision)
                                } label: { Label("Start workflow", symbol: .playFill).labelStyle(.iconOnly) }
                                    .buttonStyle(.borderless)
                                    .disabled(duplicating || !endpoint.isConnected)
                                    .help("Start workflow")
                                    .accessibilityIdentifier("workflow-quick-start-\(definition.id)")
                                Button { duplicate(definition) } label: { Label("Duplicate configuration", symbol: .docOnDoc).labelStyle(.iconOnly) }
                                    .buttonStyle(.borderless)
                                    .disabled(loading || deleting || duplicating || !endpoint.isConnected)
                                    .help("Duplicate configuration")
                                    .accessibilityIdentifier("workflow-duplicate-\(definition.id)")
                            }
                            .listRowBackground(isSelected ? Color.accentColor.opacity(0.14) : nil)
                        }
                        if configurations.items.isEmpty {
                            VStack(alignment: .leading, spacing: 8) {
                                Text("Create your first workflow from a built-in template or start from scratch.")
                                    .font(.callout)
                                    .foregroundStyle(.secondary)
                                ForEach(Self.featuredScenarios) { scenario in
                                    Button { openQuickTemplate(scenario, hostID: configurations.hostID) } label: {
                                        HStack {
                                            VStack(alignment: .leading, spacing: 2) {
                                                Text(scenario.title).font(.subheadline.weight(.medium))
                                                Text(scenario.goal).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                                            }
                                            Spacer()
                                            Symbols.chevronRight.image.font(.caption).foregroundStyle(.tertiary)
                                        }
                                        .contentShape(Rectangle())
                                    }
                                    .buttonStyle(.plain)
                                    .disabled(duplicating || !endpoint.isConnected || !endpoint.isSupported)
                                    .accessibilityIdentifier("workflow-quick-template-\(scenario.id)")
                                }
                                HStack(spacing: 12) {
                                    Button("Browse all templates…") { showingNewWorkflowPicker = true }
                                        .accessibilityIdentifier("workflow-browse-templates")
                                    Button("Blank workflow") { openBlankDraft(hostID: configurations.hostID) }
                                        .accessibilityIdentifier("workflow-empty-blank")
                                }
                                .buttonStyle(.borderless)
                                .disabled(duplicating || !endpoint.isConnected || !endpoint.isSupported)
                            }
                            .padding(.vertical, 4)
                        } else if filteredDefinitions.isEmpty {
                            Text("No workflows match “\(searchQuery)”.").foregroundStyle(.secondary)
                        } else {
                            Button { showingNewWorkflowPicker = true } label: {
                                Label("New from template…", symbol: .sparkles)
                                    .font(.callout)
                            }
                            .buttonStyle(.borderless)
                            .disabled(duplicating || !endpoint.isConnected || !endpoint.isSupported)
                            .accessibilityIdentifier("workflow-from-template")
                        }
                    }
                    Section {
                        if runs == nil, loading {
                            ProgressView("Loading runs…")
                        } else if historyRuns.isEmpty {
                            if activeRuns.isEmpty {
                                Text("No runs yet").foregroundStyle(.secondary)
                            } else {
                                Text("No completed runs yet").foregroundStyle(.secondary)
                            }
                        } else if showingHistory {
                            ForEach(historyRuns) { run in
                                runRow(run, hostID: configurations.hostID, allowRerun: true)
                            }
                        }
                    } header: {
                        HStack {
                            Text(historyRuns.isEmpty ? "History" : "History · \(historyRuns.count)")
                            Spacer()
                            if !historyRuns.isEmpty {
                                Button(showingHistory ? "Hide" : "Show") { showingHistory.toggle() }
                                    .font(.caption)
                                    .buttonStyle(.borderless)
                                    .accessibilityIdentifier("workflow-history-toggle")
                            }
                        }
                    }
                } else if error == nil {
                    ProgressView("Loading workflows…")
                }
                if let error {
                    Section { Text(error).foregroundStyle(.red) }
                }
            }
        }
        .navigationTitle(endpoint.name)
        .toolbar {
            if !selectionMode.isSplit {
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        guard configurations?.hostID != nil else { return }
                        showingNewWorkflowPicker = true
                    } label: { Label("New workflow", symbol: .plus) }
                        .disabled(configurations == nil || duplicating || !endpoint.isConnected || !endpoint.isSupported)
                        .help("New workflow")
                        .accessibilityIdentifier("workflow-new-button")
                }
            }
        }
        .sheet(isPresented: $showingNewWorkflowPicker, onDismiss: {
            starting = savedForStart
            savedForStart = nil
            Task { await refresh() }
        }) {
            if let configurations {
                AgentWorkflowCreationSheet(
                    endpoint: endpoint,
                    hostID: configurations.hostID,
                    title: "New workflow",
                    createAgent: createAgent,
                    existingConfigurations: configurations.items,
                    initialActiveRuns: runs,
                    navigation: navigation,
                    openAgent: openAgent,
                    fromSplitSidebar: selectionMode.isSplit,
                    onStartSaved: { savedForStart = StartRequest(definitionID: $0.id, expectedRevision: $0.revision) }
                )
            }
        }
        .sheet(item: $editing, onDismiss: {
            starting = savedForStart
            savedForStart = nil
            Task { await refresh() }
        }) { draft in
            AgentWorkflowEditor(
                endpoint: endpoint,
                definition: draft.definition,
                isNew: true,
                createAgent: createAgent,
                existingConfigurations: configurations?.items ?? [],
                initialActiveRuns: runs,
                onStart: { savedForStart = StartRequest(definitionID: $0.id, expectedRevision: $0.revision) },
                initialScenario: draft.scenario,
                initialBlank: draft.isBlank,
                expandRolesOnOpen: draft.expandRoles
            )
        }
        .sheet(item: $starting, onDismiss: { Task { await refresh() } }) { request in
            if let hostID = configurations?.hostID {
                AgentWorkflowStartView(
                    endpoint: endpoint,
                    hostID: hostID,
                    definitionID: request.definitionID,
                    expectedRevision: request.expectedRevision,
                    createAgent: createAgent,
                    initialActiveRuns: runs,
                    sourceRunID: request.sourceRunID,
                    fromSplitSidebar: selectionMode.isSplit,
                    navigation: navigation,
                    openAgent: openAgent
                )
            }
        }
        .confirmationDialog("Delete this run and its handoff history?", isPresented: $confirmingDelete, presenting: pendingDeletion) { run in
            Button("Delete run", role: .destructive) { delete(run) }
                .disabled(loading || deleting || !endpoint.isConnected)
                .accessibilityIdentifier("workflow-confirm-delete-run")
        } message: { _ in
            Text("The configuration and Agent tabs stay available.")
        }
        .refreshable { await refresh() }
        .task(id: scenePhase) {
            guard scenePhase == .active else { return }
            while !Task.isCancelled {
                await refresh()
                do { try await Task.sleep(for: .seconds(5)) } catch { return }
            }
        }
    }

    private func openQuickTemplate(_ scenario: AgentWorkflowScenario, hostID: UUID) {
        do {
            var definition = try scenario.definition(hostID: hostID)
            definition.name = ""
            editing = EditorDraft(definition: definition, scenario: scenario, isBlank: false, expandRoles: true)
            error = nil
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func openBlankDraft(hostID: UUID) {
        editing = EditorDraft(
            definition: .init(name: "", hostID: hostID, nodes: [], edges: [], entryNodeID: UUID()),
            scenario: nil,
            isBlank: true,
            expandRoles: false
        )
    }

    private func refresh() async {
        guard !loading, !deleting, !duplicating else { return }
        loading = true
        defer { loading = false }
        do {
            let saved = try await endpoint.configurations(hostID: configurations?.hostID)
            try Task.checkCancellation()
            configurations = saved
            error = nil
            let history = try await endpoint.runs(hostID: saved.hostID)
            try Task.checkCancellation()
            runs = history
        } catch {
            guard !Task.isCancelled else { return }
            self.error = error.localizedDescription
        }
    }

    private func deleteButton(_ run: AgentWorkflowRunSummary) -> some View {
        Button(role: .destructive) {
            pendingDeletion = run
            confirmingDelete = true
        } label: { Label("Delete run", symbol: .trash) }
            .disabled(loading || deleting || duplicating || !endpoint.isConnected)
    }

    private func duplicate(_ definition: AgentWorkflowDefinitionSummary) {
        guard !loading, !deleting, !duplicating, let hostID = configurations?.hostID else { return }
        let path = navigation.path
        duplicating = true
        Task {
            defer { duplicating = false }
            do {
                let source = try await endpoint.request(.definition(definition.id), hostID: hostID)
                guard navigation.path == path else { return }
                guard let original = source.definition else { throw AgentWorkflowError("The configuration is unavailable.") }
                editing = EditorDraft(definition: original.duplicated(), scenario: nil, isBlank: false, expandRoles: false)
                error = nil
            } catch { self.error = error.localizedDescription }
        }
    }

    private func delete(_ run: AgentWorkflowRunSummary) {
        guard !loading, !deleting, !duplicating, let hostID = configurations?.hostID else { return }
        deleting = true
        Task {
            defer { deleting = false }
            do {
                _ = try await endpoint.request(.deleteRun(run.id, expectedRevision: run.revision), hostID: hostID)
                runs?.removeAll { $0.id == run.id }
                if navigation.path.last == .run(route: endpoint.id, hostID: hostID, id: run.id) {
                    navigation.path = [.host(endpoint.id)]
                }
                error = nil
            } catch { self.error = error.localizedDescription }
        }
    }
}

@MainActor
struct AgentWorkflowConfigurationView: View {
    private struct CatalogSelection: Equatable {
        var bindings: [UUID: AgentWorkflowTarget?] = [:]
        var retry = 0
    }

    let endpoint: AgentWorkflowEndpoint
    let hostID: UUID
    let definitionID: UUID
    let openAgent: (AgentWorkflowInstance) -> Void
    let createAgent: ((UUID) async throws -> AgentWorkflowAgentCreation)?
    var navigation = AgentWorkflowNavigation()
    var onDeleted: (() -> Void)?
    @Environment(\.dismiss) private var dismiss
    @State private var definition: AgentWorkflowDefinition?
    @State private var definitionReload = 0
    @State private var detailVisible = false
    @State private var attachments: [UUID: AgentWorkflowAttachment]?
    @State private var attachmentReads: [Set<UUID>: Task<[UUID: AgentWorkflowAttachment], Error>] = [:]
    @State private var editing: AgentWorkflowDefinition?
    @State private var instances: [AgentWorkflowInstance]?
    @State private var sessionDirectories: [AgentWorkflowSessionReference: String] = [:]
    @State private var instanceRead: (selection: CatalogSelection, task: Task<[AgentWorkflowInstance], Error>)?
    @State private var catalogSelection = CatalogSelection()
    @State private var showingStart = false
    @State private var busy = false
    @State private var error: String?
    @State private var attachmentError: String?
    @State private var agentError: String?
    @State private var confirmingDelete = false

    private var missingAgentLabel: String {
        instanceRead != nil || instances == nil && agentError == nil ? "Checking Agent…" : "Agent unavailable"
    }

    private var loadingAttachments: Bool {
        attachments == nil && attachmentError == nil && definition?.attachmentIDs.isEmpty == false
    }

    private var needsSessionDirectories: Bool {
        guard let definition else { return false }
        return definition.agentInstanceIDs.contains { roleID in
            guard let spec = definition.launchSpec(for: roleID) else { return false }
            return spec.workingDirectory?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false
                && definition.normalizedWorkingDirectoryInput == nil
                && (spec.destination == .existingRoom || spec.destination == .followBoundRole)
        }
    }

    var body: some View {
        let attachmentIDs = definition?.attachmentIDs
        let selection = catalogSelection
        Form {
            if let definition {
                let directoryCheck = AgentWorkflowDirectoryCheck.evaluate(
                    definition: definition,
                    instances: instances ?? [],
                    sessionDirectories: sessionDirectories,
                    homeDirectory: endpoint.hostHomeDirectory
                )
                Section("Initial task") {
                    Text(verbatim: definition.initialInput.text).textSelection(.enabled)
                    if let targetDir = definition.normalizedWorkingDirectoryInput {
                        LabeledContent("Target directory", value: targetDir)
                            .textSelection(.enabled)
                            .accessibilityIdentifier("workflow-configuration-target-directory")
                    }
                    if loadingAttachments, !definition.initialInput.attachmentIDs.isEmpty {
                        ProgressView("Loading attachments…")
                    } else {
                        ForEach(definition.initialInput.attachmentIDs, id: \.self) { AgentWorkflowAttachmentLabel(attachment: attachments?[$0]) }
                    }
                }
                Section("Roles") {
                    if directoryCheck.hasWarning {
                        AgentWorkflowDirectoryWarningBanner(check: directoryCheck, context: .detail)
                    }
                    ForEach(definition.agents) { participant in
                        let instance = definition.instance(for: participant.id, in: instances ?? [])
                        let launchSpec = definition.launchSpec(for: participant.id)
                        let roleCheck = directoryCheck.roles.first { $0.roleID == participant.id }
                        let differs = roleCheck?.differsFromTarget == true || roleCheck?.differsFromPeers == true
                        VStack(alignment: .leading) {
                            Text(participant.name).font(.headline)
                            if let instance {
                                Text(instance.displayName).font(.caption).foregroundStyle(.secondary)
                                Text(instance.workingDirectory)
                                    .font(.caption)
                                    .foregroundStyle(differs ? Color.orange : Color.secondary)
                            } else if let launchSpec {
                                Text("Auto-create · \(launchSpec.summaryText)").font(.caption).foregroundStyle(.secondary)
                                let resolved = roleCheck?.rawDirectory
                                    ?? definition.resolvedWorkingDirectory(
                                        for: participant.id,
                                        in: instances ?? [],
                                        sessionDirectories: sessionDirectories
                                    )
                                Text(resolved ?? "\(launchSpec.destination.title) (directory resolved on Host)")
                                    .font(.caption)
                                    .foregroundStyle(differs ? Color.orange : Color.secondary)
                            } else {
                                Text(missingAgentLabel).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        .accessibilityElement(children: .contain)
                        .accessibilityIdentifier("workflow-configuration-role-\(participant.id)")
                    }
                    if let agentError {
                        Text(agentError).font(.caption).foregroundStyle(.red)
                    }
                }
                if !definition.nodes.isEmpty {
                    Section("Workflow map") { AgentWorkflowDiagram(definition: definition) }
                }
                Section("Steps") {
                    ForEach(definition.nodes) { node in
                        VStack(alignment: .leading, spacing: 6) {
                            nodeLabel(node, definition: definition)
                                .accessibilityElement(children: .contain)
                                .accessibilityIdentifier("workflow-configuration-step-\(node.id)")
                            NavigationLink(node.kind == .content ? "Preview output" : "Preview task input") {
                                AgentWorkflowInputPreview(definition: definition, node: node, attachments: attachments ?? [:])
                            }
                            .disabled(loadingAttachments)
                            .accessibilityIdentifier("workflow-configuration-preview-\(node.id)")
                        }
                    }
                }
                Section {
                    if let loop = definition.loop {
                        LabeledContent("Loop", value: "Up to \(loop.maximumRounds) rounds")
                        LabeledContent("Repeat from", value: definition.nodes.first { $0.id == (loop.entryNodeID ?? definition.entryNodeID) }?.name ?? "Unavailable")
                        Text(loop.includesResult ? "The final step's output is passed to the repeat entry." : "Repeating waits for the final step without passing its output.")
                            .font(.caption).foregroundStyle(.secondary)
                    } else {
                        Text("Run once after all dependencies finish.")
                    }
                    Button("Start workflow…") { showingStart = true }
                        .disabled(busy || !endpoint.isConnected)
                } footer: {
                    Text("Starting authorizes these Agents to exchange task results. Steps with finish permission can request completion. Other instances receive no access.")
                }
                Section {
                    Button("Delete configuration", role: .destructive) { confirmingDelete = true }
                        .disabled(busy || !endpoint.isConnected)
                }
            } else if error == nil {
                ProgressView("Loading configuration…")
            }
            if let error {
                Section { Text(error).foregroundStyle(.red).textSelection(.enabled) }
            }
            if let attachmentError {
                Section { Text(attachmentError).foregroundStyle(.red).textSelection(.enabled) }
            }
        }
        .formStyle(.grouped)
        .navigationTitle(definition?.name ?? "Configuration")
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button("Edit") { editing = definition }.disabled(definition == nil || busy || !endpoint.isConnected)
                    .accessibilityIdentifier("workflow-edit-configuration")
            }
        }
        .sheet(item: $editing, onDismiss: editorDismissed) { draft in
            AgentWorkflowEditor(
                endpoint: endpoint, definition: draft, isNew: false, createAgent: createAgent, initialInstances: instances,
                readInstances: readInstances, readAttachments: { try await readAttachments(draft.attachmentIDs) }
            )
        }
        .sheet(isPresented: $showingStart) {
            AgentWorkflowStartView(endpoint: endpoint, hostID: hostID, definitionID: definitionID, createAgent: createAgent, navigation: navigation, openAgent: openAgent)
        }
        .confirmationDialog("Delete this configuration?", isPresented: $confirmingDelete) {
            if let definition {
                Button("Delete configuration", role: .destructive) {
                    busy = true
                    Task {
                        defer { busy = false }
                        do {
                            _ = try await endpoint.request(.deleteDefinition(definition.id, expectedRevision: definition.revision), hostID: hostID)
                            if let onDeleted {
                                onDeleted()
                            } else {
                                dismiss()
                            }
                        } catch { self.error = error.localizedDescription }
                    }
                }
            }
        } message: { Text("Existing runs keep their saved configuration and results.") }
        .onAppear { detailVisible = true }
        .onDisappear {
            detailVisible = false
            if editing == nil {
                cancelReads()
            }
        }
        .task(id: definitionReload) { await loadDefinition() }
        .task(id: attachmentIDs) {
            guard let attachmentIDs else { return }
            _ = try? await readAttachments(attachmentIDs)
        }
        .task(id: selection) { await readParticipatingAgents(selection) }
        .task(id: needsSessionDirectories) {
            guard needsSessionDirectories else { return }
            do {
                let response = try await endpoint.request(.launchCatalog(pluginID: nil, providerID: nil, refresh: false), hostID: hostID)
                try Task.checkCancellation()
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
    }

    private func nodeLabel(_ node: AgentWorkflowNode, definition: AgentWorkflowDefinition) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Label(node.name, symbol: node.kind.stepSymbol).font(.headline)
            if node.kind != .agent {
                Text(node.kind.stepTitle).font(.caption).foregroundStyle(.secondary)
            } else if let instance = definition.instance(for: node.agentInstanceID, in: instances ?? []) {
                if let role = definition.agents.first(where: { $0.id == node.agentInstanceID }) {
                    Text(role.name).font(.caption).foregroundStyle(.secondary)
                }
                Text("\(instance.displayName) · \(instance.readiness.title)")
                    .font(.caption).foregroundStyle(.secondary)
            } else if let launchSpec = definition.launchSpec(for: node.agentInstanceID) {
                if let role = definition.agents.first(where: { $0.id == node.agentInstanceID }) {
                    Text(role.name).font(.caption).foregroundStyle(.secondary)
                }
                Text("Auto-create · \(launchSpec.summaryText)")
                    .font(.caption).foregroundStyle(.secondary)
            } else {
                Text(missingAgentLabel).font(.caption).foregroundStyle(.secondary)
            }
            Text(node.id == definition.entryNodeID ? "Entry" : "Waits for: " + definition.upstream(of: node.id).map(\.name).joined(separator: ", "))
                .font(.caption).foregroundStyle(.secondary)
            if let selection = node.modelSelection {
                Text(selection.model + (selection.effort.map { " · \($0)" } ?? ""))
                    .font(.caption).foregroundStyle(.secondary)
            }
            ForEach(definition.edges.filter { $0.target == node.id }, id: \.source) { edge in
                let source = definition.nodes.first { $0.id == edge.source }?.name ?? "Unavailable"
                Text("\(source): \(edge.includesResult ? "output and attachments" : "completion only")")
                    .font(.caption).foregroundStyle(.secondary)
            }
            let scope = node.initialTaskScope == .firstRoundOnly ? " · First round only" : ""
            Text("Original task: \(definition.initialTask(for: node).title)\(scope)").font(.caption).foregroundStyle(.secondary)
            if !node.input.text.isEmpty {
                Text(verbatim: node.input.text)
            }
            if
                let exit = definition.loopExit, exit.source == node.id,
                let target = definition.nodes.first(where: { $0.id == exit.target }) {
                Label("On approval: \(target.name)", symbol: .checkmarkCircle).font(.caption)
            } else if node.allowsFinish {
                Label("Can end this workflow", symbol: .checkmarkCircle).font(.caption)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 4)
        .contentShape(Rectangle())
    }

    private func loadDefinition() async {
        do {
            let response = try await endpoint.request(.definition(definitionID), hostID: hostID)
            guard let value = response.definition else { throw AgentWorkflowError("The configuration is unavailable.") }
            try Task.checkCancellation()
            if definition?.attachmentIDs != value.attachmentIDs {
                attachments = nil
                attachmentError = nil
            }
            let resolved = value.resolvingAgents(in: instances ?? [])
            definition = resolved
            let bindings = Dictionary(value.agents.map { ($0.id, value.agentTargets?[$0.id]) }, uniquingKeysWith: { first, _ in first })
            let retry = needsCatalogRead(for: resolved) ? catalogSelection.retry + 1 : catalogSelection.retry
            catalogSelection = CatalogSelection(bindings: bindings, retry: retry)
            error = nil
            if attachmentError != nil {
                _ = try? await readAttachments(value.attachmentIDs)
            }
        } catch {
            guard !Task.isCancelled else { return }
            self.error = error.localizedDescription
        }
    }

    private func editorDismissed() {
        if !detailVisible {
            cancelReads()
        }
        definitionReload += 1
    }

    private func cancelReads() {
        instanceRead?.task.cancel()
        instanceRead = nil
        for pending in attachmentReads.values {
            pending.cancel()
        }
        attachmentReads.removeAll()
    }

    private func readAttachments(_ ids: Set<UUID>) async throws -> [UUID: AgentWorkflowAttachment] {
        try Task.checkCancellation()
        if let pending = attachmentReads[ids] {
            return try await pending.value
        }
        if definition?.attachmentIDs == ids, let attachments {
            return attachments
        }
        let pending = Task { [endpoint, hostID] in
            let metadata = try await endpoint.attachments(Array(ids), hostID: hostID)
            return Dictionary(uniqueKeysWithValues: metadata.map { ($0.id, $0) })
        }
        attachmentReads[ids] = pending
        defer {
            if !pending.isCancelled {
                attachmentReads[ids] = nil
            }
        }
        do {
            let values = try await pending.value
            guard !pending.isCancelled else { throw CancellationError() }
            if definition?.attachmentIDs == ids {
                attachments = values
                attachmentError = nil
            }
            return values
        } catch {
            if !pending.isCancelled, definition?.attachmentIDs == ids {
                attachmentError = error.localizedDescription
            }
            throw error
        }
    }

    private func openableInstance(for agentID: UUID?, in definition: AgentWorkflowDefinition) -> AgentWorkflowInstance? {
        guard
            let instance = definition.instance(for: agentID, in: instances ?? []),
            instance.readiness != .unavailable else { return nil }
        return instance
    }

    private func needsCatalogRead(for definition: AgentWorkflowDefinition) -> Bool {
        definition.agents.contains { agentError != nil || openableInstance(for: $0.id, in: definition) == nil }
    }

    private func readParticipatingAgents(_ selection: CatalogSelection) async {
        guard !selection.bindings.isEmpty else { return }
        if let pending = instanceRead, pending.selection != selection {
            _ = try? await pending.task.value
        }
        guard selection == catalogSelection, let definition else { return }
        _ = try? await readInstances(useCached: !needsCatalogRead(for: definition))
    }

    private func readInstances(useCached: Bool) async throws -> [AgentWorkflowInstance] {
        try Task.checkCancellation()
        if let instanceRead {
            return try await instanceRead.task.value
        }
        if useCached, let instances {
            return instances
        }
        let pending = Task {
            defer {
                if !Task.isCancelled {
                    instanceRead = nil
                }
            }
            do {
                let values = try await endpoint.instances(hostID: hostID)
                try Task.checkCancellation()
                instances = values
                definition = definition?.resolvingAgents(in: values)
                agentError = nil
                return values
            } catch {
                if !Task.isCancelled {
                    agentError = error.localizedDescription
                }
                throw error
            }
        }
        instanceRead = (catalogSelection, pending)
        return try await pending.value
    }
}
