import CtrlxNetworking
import Dependencies
import SwiftUI

@MainActor
public struct AgentWorkflowsView: View {
    private let endpoints: () -> [AgentWorkflowEndpoint]
    private let openAgent: (String, AgentWorkflowInstance) -> Void
    private let createAgent: ((String, UUID) async throws -> AgentWorkflowAgentCreation)?
    private let close: (() -> Void)?
    private let navigation: AgentWorkflowNavigation
    private let usesSplitView: Bool
    private let isEmbeddedTab: Bool
    private let openAllWorkflows: ((String) -> Void)?

    public init(
        endpoints: @escaping () -> [AgentWorkflowEndpoint],
        openAgent: @escaping (String, AgentWorkflowInstance) -> Void,
        createAgent: ((String, UUID) async throws -> AgentWorkflowAgentCreation)? = nil,
        close: (() -> Void)? = nil,
        navigation: AgentWorkflowNavigation = .init(),
        usesSplitView: Bool = false,
        isEmbeddedTab: Bool = false,
        openAllWorkflows: ((String) -> Void)? = nil
    ) {
        self.endpoints = endpoints
        self.openAgent = openAgent
        self.createAgent = createAgent
        self.close = close
        self.navigation = navigation
        self.usesSplitView = usesSplitView
        self.isEmbeddedTab = isEmbeddedTab
        self.openAllWorkflows = openAllWorkflows
    }

    public var body: some View {
        Group {
            if usesSplitView {
                splitViewBody
            } else if isEmbeddedTab {
                embeddedTabBody
                    .modifier(AgentWorkflowDraftNavigationAlert(navigation: navigation))
            } else {
                stackBody
                    .modifier(AgentWorkflowDraftNavigationAlert(navigation: navigation))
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
                                Text(AgentWorkflowHostStatusText.label(for: endpoint))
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
                destinationView(for: destination, in: endpoints(), showsQuickStartFirst: false)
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

    private var embeddedTabBody: some View {
        let available = endpoints()
        let selectedRoute = AgentWorkflowRouteResolution.resolvedHostRoute(in: available, navigation: navigation)
        let detailPath = Binding<[AgentWorkflowNavigation.Destination]>(
            get: {
                guard let selectedRoute else { return [] }
                let filtered = navigation.path.filter { $0.route == selectedRoute }
                if case .host = filtered.first {
                    return Array(filtered.dropFirst())
                }
                return filtered
            },
            set: { newDetail in
                guard let selectedRoute else { return }
                let targetPath = [.host(selectedRoute)] + newDetail
                navigation.requestNavigation(to: targetPath, source: .userSelection)
            }
        )
        return NavigationStack(path: detailPath) {
            Group {
                if let selectedRoute, let activeEndpoint = available.first(where: { $0.id == selectedRoute }) {
                    let open: (AgentWorkflowInstance) -> Void = { instance in
                        openAgent(activeEndpoint.id, instance)
                    }
                    let create = createAgent.map { action in { hostID in try await action(activeEndpoint.id, hostID) } }
                    AgentWorkflowHostView(
                        endpoint: activeEndpoint,
                        createAgent: create,
                        navigation: navigation,
                        openAgent: open,
                        selectionMode: .stack,
                        hostSwitcher: available.count > 1 ? .init(
                            endpoints: available,
                            selectedRoute: selectedRoute,
                            onSelect: { newRoute in
                                guard newRoute != selectedRoute else { return }
                                navigation.requestNavigation(to: [.host(newRoute)], source: .userSelection)
                            }
                        ) : nil
                    )
                    .id(activeEndpoint.id)
                } else {
                    ContentUnavailableView(
                        "No Host Paired",
                        symbol: .laptopcomputer,
                        description: "Pair a Host Mac to create and monitor workflows."
                    )
                    .navigationTitle("Workflows")
                }
            }
            .navigationDestination(for: AgentWorkflowNavigation.Destination.self) { destination in
                destinationView(for: destination, in: available, showsQuickStartFirst: true)
            }
        }
        .task(id: selectedRoute) {
            guard let selectedRoute, navigation.path.isEmpty, navigation.activeStartDraft?.blocksNavigation != true else { return }
            navigation.applyNavigationImmediately(to: [.host(selectedRoute)])
        }
    }

    private var splitViewBody: some View {
        NavigationSplitView {
            AgentWorkflowSidebarListView(
                endpoints: endpoints,
                openAgent: openAgent,
                createAgent: createAgent,
                navigation: navigation
            )
            .navigationSplitViewColumnWidth(min: 280, ideal: 340, max: 440)
        } detail: {
            AgentWorkflowDetailPaneView(
                endpoints: endpoints,
                openAgent: openAgent,
                createAgent: createAgent,
                navigation: navigation
            )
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

    @ViewBuilder
    private func destinationView(
        for destination: AgentWorkflowNavigation.Destination,
        in available: [AgentWorkflowEndpoint],
        showsQuickStartFirst: Bool
    ) -> some View {
        if let endpoint = available.first(where: { $0.id == destination.route }) {
            let open: (AgentWorkflowInstance) -> Void = { instance in
                openAgent(endpoint.id, instance)
            }
            let create = createAgent.map { action in { hostID in try await action(endpoint.id, hostID) } }
            switch destination {
            case .host:
                AgentWorkflowHostView(endpoint: endpoint, createAgent: create, navigation: navigation, openAgent: open)
                    .id(endpoint.id)
            case let .configuration(_, hostID, id):
                if showsQuickStartFirst {
                    AgentWorkflowConfigurationDetailHost(
                        endpoint: endpoint,
                        hostID: hostID,
                        definitionID: id,
                        openAgent: open,
                        createAgent: create,
                        navigation: navigation,
                        fromSplitSidebar: false,
                        onDeleted: {
                            if navigation.path.last == .configuration(route: endpoint.id, hostID: hostID, id: id) {
                                navigation.applyNavigationImmediately(to: [.host(endpoint.id)])
                            }
                        }
                    )
                } else {
                    AgentWorkflowConfigurationView(endpoint: endpoint, hostID: hostID, definitionID: id, openAgent: open, createAgent: create, navigation: navigation)
                }
            case let .run(_, hostID, id):
                AgentWorkflowRunView(endpoint: endpoint, hostID: hostID, runID: id, openAgent: open, navigation: navigation, createAgent: create)
            case let .schedule(_, hostID, id):
                AgentScheduleDetailView(
                    endpoint: endpoint,
                    hostID: hostID,
                    scheduleID: id,
                    openAgent: open,
                    navigation: navigation,
                    onDeleted: {
                        if navigation.path.last == .schedule(route: endpoint.id, hostID: hostID, id: id) {
                            navigation.applyNavigationImmediately(to: [.host(endpoint.id)])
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
                    openAllWorkflows: openAllWorkflows.map { action in { action(endpoint.id) } }
                )
            }
        } else {
            ContentUnavailableView("Host unavailable", symbol: .exclamationmarkTriangle)
        }
    }
}

/// Reusable Workflows sidebar list column shared by Mac main window's Workflows tab
/// and the standalone Workflows split window.
@MainActor
public struct AgentWorkflowSidebarListView: View {
    private let endpoints: () -> [AgentWorkflowEndpoint]
    private let openAgent: (String, AgentWorkflowInstance) -> Void
    private let createAgent: ((String, UUID) async throws -> AgentWorkflowAgentCreation)?
    private let navigation: AgentWorkflowNavigation
    private let isActive: () -> Bool
    @Dependency(ClipboardClient.self) private var clipboard

    public init(
        endpoints: @escaping () -> [AgentWorkflowEndpoint],
        openAgent: @escaping (String, AgentWorkflowInstance) -> Void,
        createAgent: ((String, UUID) async throws -> AgentWorkflowAgentCreation)? = nil,
        navigation: AgentWorkflowNavigation,
        isActive: @escaping () -> Bool = { true }
    ) {
        self.endpoints = endpoints
        self.openAgent = openAgent
        self.createAgent = createAgent
        self.navigation = navigation
        self.isActive = isActive
    }

    public var body: some View {
        let available = endpoints()
        let selectedRoute = AgentWorkflowRouteResolution.resolvedHostRoute(in: available, navigation: navigation)
        let activeEndpoint = available.first { $0.id == selectedRoute }
        let detail = AgentWorkflowRouteResolution.resolvedSplitDetail(for: selectedRoute, navigation: navigation)
        let queuedDrafts = navigation.validQueuedRemovedHostDrafts
        return VStack(spacing: 0) {
            if detail == nil, !queuedDrafts.isEmpty, !navigation.hasBlockingWork {
                AgentWorkflowQueuedRemovedHostDraftBanner(
                    count: queuedDrafts.count,
                    onReview: { navigation.promoteNextQueuedRemovedHostDraftIfNeeded() }
                )
                Divider()
            }
            if available.count > 1, let selectedRoute {
                HStack(spacing: 8) {
                    Picker("Host", selection: Binding(
                        get: { selectedRoute },
                        set: { newRoute in
                            guard newRoute != selectedRoute else { return }
                            navigation.requestNavigation(to: [.host(newRoute)], source: .userSelection)
                        }
                    )) {
                        ForEach(available) { endpoint in
                            Text("\(endpoint.name) · \(AgentWorkflowHostStatusText.shortLabel(for: endpoint))").tag(endpoint.id)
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
                    selectionMode: .splitDetail(selected: detail),
                    isActive: isActive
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
    }
}

/// Reusable Workflows detail pane shared by Mac main window's Workflows tab
/// and the standalone Workflows split window.
@MainActor
public struct AgentWorkflowDetailPaneView: View {
    private let endpoints: () -> [AgentWorkflowEndpoint]
    private let openAgent: (String, AgentWorkflowInstance) -> Void
    private let createAgent: ((String, UUID) async throws -> AgentWorkflowAgentCreation)?
    private let navigation: AgentWorkflowNavigation
    private let isActive: () -> Bool
    @Dependency(ClipboardClient.self) private var clipboard

    public init(
        endpoints: @escaping () -> [AgentWorkflowEndpoint],
        openAgent: @escaping (String, AgentWorkflowInstance) -> Void,
        createAgent: ((String, UUID) async throws -> AgentWorkflowAgentCreation)? = nil,
        navigation: AgentWorkflowNavigation,
        isActive: @escaping () -> Bool = { true }
    ) {
        self.endpoints = endpoints
        self.openAgent = openAgent
        self.createAgent = createAgent
        self.navigation = navigation
        self.isActive = isActive
    }

    public var body: some View {
        let available = endpoints()
        let availableRoutes = Set(available.map(\.id))
        let selectedRoute = AgentWorkflowRouteResolution.resolvedHostRoute(in: available, navigation: navigation)
        let detail = AgentWorkflowRouteResolution.resolvedSplitDetail(
            for: selectedRoute,
            availableRoutes: availableRoutes,
            navigation: navigation
        )
        let queuedDrafts = navigation.validQueuedRemovedHostDrafts
        return VStack(spacing: 0) {
            if !queuedDrafts.isEmpty, !navigation.hasBlockingWork {
                AgentWorkflowQueuedRemovedHostDraftBanner(
                    count: queuedDrafts.count,
                    onReview: { navigation.promoteNextQueuedRemovedHostDraftIfNeeded() }
                )
                Divider()
            }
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
                        AgentWorkflowConfigurationDetailHost(
                            endpoint: endpoint,
                            hostID: hostID,
                            definitionID: id,
                            openAgent: open,
                            createAgent: create,
                            navigation: navigation,
                            fromSplitSidebar: true,
                            onDeleted: {
                                if navigation.path.last == .configuration(route: endpoint.id, hostID: hostID, id: id) {
                                    navigation.applyNavigationImmediately(to: [.host(endpoint.id)])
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
                                    navigation.applyNavigationImmediately(to: [.host(endpoint.id)])
                                }
                            }
                        )
                    case let .schedule(_, hostID, id):
                        AgentScheduleDetailView(
                            endpoint: endpoint,
                            hostID: hostID,
                            scheduleID: id,
                            openAgent: open,
                            navigation: navigation,
                            onDeleted: {
                                if navigation.path.last == .schedule(route: endpoint.id, hostID: hostID, id: id) {
                                    navigation.applyNavigationImmediately(to: [.host(endpoint.id)])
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
                            openAllWorkflows: { navigation.requestNavigation(to: [.host(endpoint.id)], source: .userSelection) }
                        )
                    }
                } else if
                    let activeDraft = navigation.activeStartDraft,
                    navigation.preservedRemovedHostDetail(availableRoutes: availableRoutes) != nil {
                    AgentWorkflowUnavailableHostDraftView(
                        draft: activeDraft,
                        stored: navigation.draft(for: activeDraft),
                        fallbackRoute: selectedRoute,
                        navigation: navigation,
                        copyText: { clipboard.setString($0) }
                    )
                } else {
                    splitEmptyDetail
                }
            }
            .id(detail)
        }
        .onChange(of: available.map(\.id), initial: true) { _, routeIDs in
            navigation.reconcileRemovedHosts(
                availableRoutes: Set(routeIDs),
                fallbackRoute: selectedRoute
            )
        }
        .onChange(of: navigation.resolvedStartRequestVersion) { _, _ in
            navigation.reconcileRemovedHosts(
                availableRoutes: availableRoutes,
                fallbackRoute: selectedRoute
            )
        }
        .modifier(AgentWorkflowDraftNavigationAlert(navigation: navigation))
    }

    private var splitEmptyDetail: some View {
        ContentUnavailableView(
            "Select a workflow or run",
            symbol: .flowchart,
            description: "Choose an active run or configuration from the sidebar, or click + to create a custom workflow."
        )
        .accessibilityIdentifier("workflow-split-empty")
    }
}

@MainActor
private struct AgentWorkflowQueuedRemovedHostDraftBanner: View {
    let count: Int
    let onReview: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Symbols.exclamationmarkTriangle.image
                .foregroundStyle(.orange)
            Text(
                count == 1
                    ? "An unsaved draft from an unpaired Host was saved."
                    : "\(count) unsaved drafts from unpaired Hosts were saved."
            )
            .font(.caption)
            .foregroundStyle(.primary)
            Spacer(minLength: 4)
            Button("Review draft", action: onReview)
                .buttonStyle(.bordered)
                .controlSize(.small)
                .accessibilityIdentifier("workflow-queued-removed-host-draft-review")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .background(Color.orange.opacity(0.08))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("workflow-queued-removed-host-draft-banner")
    }
}

@MainActor
struct AgentWorkflowQueuedNotificationBanner: View {
    let externalTag: String?
    let hasUnconfirmedStart: Bool
    let disabled: Bool
    let onOpen: () -> Void
    let onStay: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Symbols.bellBadgeFill.image
                .foregroundStyle(.orange)
            Text(
                externalTag == nil
                    ? "A workflow update arrived while editing this draft."
                    : "A notification arrived while editing this draft."
            )
            .font(.caption)
            .foregroundStyle(.primary)
            Spacer(minLength: 4)
            Button(hasUnconfirmedStart ? "Leave & Open" : "Discard & Open") {
                onOpen()
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .disabled(disabled)
            .accessibilityIdentifier("workflow-queued-notification-open")
            Button("Stay") {
                onStay()
            }
            .buttonStyle(.borderless)
            .controlSize(.small)
            .disabled(disabled)
            .accessibilityIdentifier("workflow-queued-notification-dismiss")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .background(Color.orange.opacity(0.08))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("workflow-queued-notification-banner")
    }
}

@MainActor
private struct AgentWorkflowUnavailableHostDraftView: View {
    let draft: AgentWorkflowNavigation.ActiveStartDraft
    let stored: AgentWorkflowNavigation.StoredStartDraft?
    let fallbackRoute: String?
    let navigation: AgentWorkflowNavigation
    let copyText: (String) -> Void
    @State private var copied = false

    var body: some View {
        let taskText = stored?.input.text ?? ""
        VStack(spacing: 0) {
            if navigation.queuedExternalNavigation != nil {
                AgentWorkflowQueuedNotificationBanner(
                    externalTag: navigation.queuedExternalNavigation?.externalTag,
                    hasUnconfirmedStart: draft.hasUnconfirmedStart,
                    disabled: navigation.isDiscardingActiveDraft,
                    onOpen: {
                        guard let claimed = navigation.claimQueuedExternalNavigationForConfirmation() else { return }
                        Task { await navigation.completeConfirmedNavigation(claimed) }
                    },
                    onStay: {
                        navigation.dismissQueuedExternalNavigation()
                    }
                )
                Divider()
            }
            VStack(alignment: .leading, spacing: 14) {
                HStack(spacing: 8) {
                    Symbols.exclamationmarkTriangle.image
                        .foregroundStyle(.orange)
                    Text("Host unavailable")
                        .font(.headline)
                }
                Text(
                    draft.hasUnconfirmedStart
                        ? "This Host is no longer paired. Your unconfirmed start request is saved and can be retried after re-pairing this Host."
                        : "This Host is no longer paired. Copy your unsaved task below before discarding this draft."
                )
                .font(.callout)
                .foregroundStyle(.secondary)

                if !taskText.isEmpty {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text("Unsaved task")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.secondary)
                            Spacer()
                            Button(copied ? "Copied" : "Copy task") {
                                copyText(taskText)
                                copied = true
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .accessibilityIdentifier("workflow-unavailable-host-copy-task")
                        }
                        ScrollView {
                            Text(taskText)
                                .font(.callout)
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .frame(maxHeight: 220)
                        .padding(10)
                        .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
                        .accessibilityIdentifier("workflow-unavailable-host-draft-text")
                    }
                }

                HStack {
                    Spacer()
                    Button(
                        draft.hasUnconfirmedStart ? "Close" : "Discard & Close",
                        role: draft.hasUnconfirmedStart ? nil : .destructive
                    ) {
                        Task { await navigation.discardPreservedRemovedHostDraft(fallbackRoute: fallbackRoute) }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(navigation.isDiscardingActiveDraft)
                    .accessibilityIdentifier("workflow-unavailable-host-discard")
                }
                Spacer(minLength: 0)
            }
            .padding(20)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("workflow-unavailable-host-draft")
    }
}

private enum AgentWorkflowHostStatusText {
    @MainActor
    static func label(for endpoint: AgentWorkflowEndpoint) -> String {
        endpoint.isReady ? (endpoint.isSupported ? "Available" : "Update Host to use workflows") : (endpoint.isConnected ? "Loading Host information…" : "Offline")
    }

    @MainActor
    static func shortLabel(for endpoint: AgentWorkflowEndpoint) -> String {
        endpoint.isReady ? (endpoint.isSupported ? "Online" : "Update needed") : (endpoint.isConnected ? "Connecting" : "Offline")
    }
}

@MainActor
public enum AgentWorkflowRouteResolution {
    public static func resolvedHostRoute(in available: [AgentWorkflowEndpoint], navigation: AgentWorkflowNavigation) -> String? {
        if let route = navigation.path.first?.route, available.contains(where: { $0.id == route }) {
            return route
        }
        if let returnRoute = navigation.returnHostRouteAfterPromotedDraft, available.contains(where: { $0.id == returnRoute }) {
            return returnRoute
        }
        return available.first(where: \.isConnected)?.id ?? available.first?.id
    }

    public static func resolvedSplitDetail(
        for selectedRoute: String?,
        availableRoutes: Set<String>? = nil,
        navigation: AgentWorkflowNavigation
    ) -> AgentWorkflowNavigation.Destination? {
        if let availableRoutes, let preserved = navigation.preservedRemovedHostDetail(availableRoutes: availableRoutes) {
            return preserved
        }
        guard let selectedRoute, let last = navigation.path.last, last.route == selectedRoute else { return nil }
        switch last {
        case .host: return nil
        case .configuration,
             .run,
             .schedule,
             .agent: return last
        }
    }
}

@MainActor
private struct AgentWorkflowDraftNavigationAlert: ViewModifier {
    let navigation: AgentWorkflowNavigation

    func body(content: Content) -> some View {
        let isUnconfirmed = navigation.activeStartDraft?.hasUnconfirmedStart == true
        let isClosing = navigation.pendingUserNavigation?.isCloseDetail == true
        let destructiveLabel = if isUnconfirmed {
            "Leave Anyway"
        } else if isClosing {
            "Discard & Close"
        } else {
            "Discard & Switch"
        }
        let messageText = if isUnconfirmed {
            "This start request has not been confirmed yet. Leaving keeps the request on the Host if it already succeeded; you can check Runs or stay to retry with the same request."
        } else if isClosing {
            "Closing will discard your unsaved task edits, role changes, and draft images for this run."
        } else {
            "Switching away will discard your unsaved task edits, role changes, and draft images for this run."
        }
        return content.alert(
            isUnconfirmed ? "Leave unconfirmed workflow start?" : "Discard workflow start draft?",
            isPresented: Binding(
                get: { navigation.pendingUserNavigation != nil },
                set: {
                    if !$0 {
                        navigation.cancelPendingUserNavigation()
                    }
                }
            )
        ) {
            Button(destructiveLabel, role: .destructive) {
                guard let claimed = navigation.claimPendingUserNavigationForConfirmation() else { return }
                Task { await navigation.completeConfirmedNavigation(claimed.request, action: claimed.action) }
            }
            .accessibilityIdentifier("workflow-draft-confirm-discard")
            Button("Keep Editing", role: .cancel) {
                navigation.cancelPendingUserNavigation()
            }
            .accessibilityIdentifier("workflow-draft-keep-editing")
        } message: {
            Text(messageText)
        }
    }
}

/// Hosts a Configuration destination in Quick Start + Details dual mode:
/// defaults to embedded `AgentWorkflowStartView` so users can immediately
/// adjust roles, write the task, and Start, with 1-click toggle to full
/// read-only Details or Edit.
@MainActor
private struct AgentWorkflowConfigurationDetailHost: View {
    let endpoint: AgentWorkflowEndpoint
    let hostID: UUID
    let definitionID: UUID
    let openAgent: (AgentWorkflowInstance) -> Void
    let createAgent: ((UUID) async throws -> AgentWorkflowAgentCreation)?
    let navigation: AgentWorkflowNavigation
    let fromSplitSidebar: Bool
    var onDeleted: (() -> Void)?

    @State private var editingDefinition: AgentWorkflowDefinition?
    @State private var loadingEditor = false
    @State private var editorError: String?
    @State private var reloadToken = 0
    @State private var editorSheetID = UUID()

    var body: some View {
        Group {
            if navigation.configurationPresentation == .details {
                AgentWorkflowConfigurationView(
                    endpoint: endpoint,
                    hostID: hostID,
                    definitionID: definitionID,
                    openAgent: openAgent,
                    createAgent: createAgent,
                    navigation: navigation,
                    onBackToQuickStart: {
                        navigation.configurationPresentation = .quickStart
                    },
                    onDeleted: onDeleted
                )
            } else {
                AgentWorkflowStartView(
                    endpoint: endpoint,
                    hostID: hostID,
                    definitionID: definitionID,
                    createAgent: createAgent,
                    fromSplitSidebar: fromSplitSidebar,
                    presentationStyle: .embedded(
                        onOpenDetails: {
                            navigation.requestNavigation(
                                to: navigation.path,
                                source: .userSelection,
                                configurationPresentation: .details
                            )
                        },
                        onEdit: { openEditor() },
                        onDeleted: onDeleted
                    ),
                    reloadToken: reloadToken,
                    navigation: navigation,
                    openAgent: openAgent
                )
            }
        }
        .sheet(item: $editingDefinition, onDismiss: {
            navigation.unregisterInternalSheet(editorSheetID)
            reloadToken &+= 1
            navigation.flushQueuedExternalNavigationIfClean()
        }) { draft in
            AgentWorkflowEditor(
                endpoint: endpoint,
                definition: draft,
                isNew: false,
                createAgent: createAgent
            )
            .onAppear { navigation.registerInternalSheet(editorSheetID, route: endpoint.id, blocksAutoDismiss: true) }
        }
        .onChange(of: navigation.internalSheetDismissToken(for: endpoint.id)) { _, _ in
            editingDefinition = nil
        }
        .onDisappear {
            navigation.unregisterInternalSheet(editorSheetID)
        }
        .alert("Could not open editor", isPresented: Binding(
            get: { editorError != nil },
            set: {
                if !$0 {
                    editorError = nil
                }
            }
        )) {
            Button("OK") { editorError = nil }
        } message: {
            Text(editorError ?? "")
        }
    }

    private func openEditor() {
        guard !loadingEditor else { return }
        loadingEditor = true
        Task {
            defer { loadingEditor = false }
            do {
                let response = try await endpoint.request(.definition(definitionID), hostID: hostID)
                guard let value = response.definition else {
                    throw AgentWorkflowError("The configuration is unavailable.")
                }
                guard !value.isReadOnlyBuiltIn else {
                    throw AgentWorkflowError("Built-in workflow configurations are read-only. Duplicate to customize.")
                }
                editingDefinition = value
            } catch {
                editorError = error.localizedDescription
            }
        }
    }
}

@MainActor
struct AgentWorkflowListLink<Content: View>: View {
    let destination: AgentWorkflowNavigation.Destination
    let navigation: AgentWorkflowNavigation
    var replacesDetail = false
    var configurationPresentation: AgentWorkflowNavigation.ConfigurationPresentation?
    @ViewBuilder let content: Content

    var body: some View {
        if replacesDetail {
            Button {
                navigation.requestNavigation(
                    to: [.host(destination.route), destination],
                    source: .userSelection,
                    configurationPresentation: configurationPresentation
                )
            } label: { content }
                .buttonStyle(.plain)
        } else {
            #if os(macOS)
                // List can retain a NavigationLink's selection after going back.
                // Each click should push, even when it targets the same row again.
                Button {
                    guard navigation.path.last != destination else { return }
                    navigation.requestNavigation(
                        to: navigation.path + [destination],
                        source: .userSelection,
                        configurationPresentation: configurationPresentation
                    )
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
    struct HostSwitcher {
        let endpoints: [AgentWorkflowEndpoint]
        let selectedRoute: String
        let onSelect: (String) -> Void
    }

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
        let isBlank: Bool
    }

    private struct StartRequest: Identifiable {
        let id = UUID()
        let definitionID: UUID
        let expectedRevision: Int?
        var sourceRunID: UUID?
    }

    let endpoint: AgentWorkflowEndpoint
    let createAgent: ((UUID) async throws -> AgentWorkflowAgentCreation)?
    let navigation: AgentWorkflowNavigation
    let openAgent: (AgentWorkflowInstance) -> Void
    var selectionMode: SelectionMode = .stack
    var hostSwitcher: HostSwitcher?
    @Environment(WorkspaceRoomStore.self) private var roomStore: WorkspaceRoomStore?
    var isActive: () -> Bool = { true }

    private enum RunRoomFilter: Hashable {
        case all
        case room(UUID)
        case other
    }

    @State private var searchQuery = ""
    @State private var runRoomFilter: RunRoomFilter = .all
    @FocusState private var isSearchFocused: Bool
    @State private var showingHistory = true
    @State private var savedForStart: StartRequest?
    @State private var starting: StartRequest?
    @State private var editorSheetID = UUID()
    @State private var configurations: (hostID: UUID, items: [AgentWorkflowDefinitionSummary])?
    @State private var runs: [AgentWorkflowRunSummary]?
    @State private var schedules: [AgentScheduleSummary]?
    @State private var scheduleHostTimeZoneID: String = TimeZone.current.identifier
    @State private var creatingSchedule = false
    @State private var runningScheduleID: UUID?
    @State private var editing: EditorDraft?
    @State private var error: String?
    @State private var deleteError: String?
    @State private var loading = false
    @State private var lastSuccessfulRefreshAt: ContinuousClock.Instant?
    @State private var pendingDeletion: AgentWorkflowRunSummary?
    @State private var confirmingDelete = false
    @State private var deleting = false
    @State private var duplicating = false
    @State private var refreshBarrier = AgentWorkflowRefreshBarrier()

    private var filteredDefinitions: [AgentWorkflowDefinitionSummary] {
        let query = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        return (configurations?.items ?? []).filter { definition in
            query.isEmpty
                || definition.name.localizedStandardContains(query)
                || (definition.tags ?? []).contains { $0.localizedStandardContains(query) }
        }
    }

    private var knownRoomIDs: Set<UUID> {
        Set((roomStore?.rooms ?? []).map(\.id))
    }

    private var hasUnmatchedRoomRuns: Bool {
        let known = knownRoomIDs
        return (runs ?? []).contains { run in
            guard let roomID = run.roomID else { return true }
            return !known.contains(roomID)
        }
    }

    private func matchesRunRoomFilter(_ run: AgentWorkflowRunSummary) -> Bool {
        switch runRoomFilter {
        case .all:
            true
        case let .room(roomID):
            run.roomID == roomID
        case .other:
            run.roomID == nil || !knownRoomIDs.contains(run.roomID!)
        }
    }

    private var runRoomFilterTitle: String {
        switch runRoomFilter {
        case .all:
            "All Rooms"
        case let .room(roomID):
            roomStore?.room(id: roomID)?.name ?? "Room"
        case .other:
            "Other / Deleted"
        }
    }

    private var activeRuns: [AgentWorkflowRunSummary] {
        (runs ?? [])
            .filter { !$0.status.isTerminal && matchesRunRoomFilter($0) }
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
            .filter { $0.status.isTerminal && matchesRunRoomFilter($0) }
            .sorted { $0.createdAt > $1.createdAt }
    }

    private static func activePriorityRank(_ run: AgentWorkflowRunSummary) -> Int {
        if run.pendingApprovalID != nil {
            return 0
        }
        if [.running, .finishing].contains(run.status), run.awaitingStepCompletion == true || run.stalledStep == true {
            return 1
        }
        if run.status == .paused, run.isRestartRecovering != true {
            return 2
        }
        return 3
    }

    private func definitionLabel(_ definition: AgentWorkflowDefinitionSummary) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text(definition.name)
                if definition.isBuiltIn == true {
                    Text("Built-in")
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1)
                        .background(.quaternary, in: .capsule)
                }
            }
            Text("\(definition.nodeCount) steps").font(.caption).foregroundStyle(.secondary)
            if let tags = definition.tags, !tags.isEmpty {
                Text(tags.joined(separator: " · ")).font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private func roomBadge(for roomID: UUID, fallbackName: String? = nil) -> some View {
        let trimmedFallback = fallbackName?.trimmingCharacters(in: .whitespacesAndNewlines)
        let name = roomStore?.room(id: roomID)?.name
            ?? (trimmedFallback?.isEmpty == false ? trimmedFallback : nil)
            ?? "Room"
        return HStack(spacing: 3) {
            Symbols.rectangleStackFill.image
                .font(.caption2)
            Text(name)
                .font(.caption2.weight(.medium))
                .lineLimit(1)
        }
        .foregroundStyle(Color.accentColor)
        .padding(.horizontal, 6)
        .padding(.vertical, 1)
        .background(Color.accentColor.opacity(0.12), in: .capsule)
    }

    @ViewBuilder
    private var runRoomFilterMenu: some View {
        let rooms = roomStore?.rooms ?? []
        if !rooms.isEmpty || runRoomFilter != .all || (hasUnmatchedRoomRuns && (runs?.isEmpty == false)) {
            Menu {
                Button {
                    runRoomFilter = .all
                } label: {
                    if runRoomFilter == .all {
                        Label("All Rooms", symbol: .checkmark)
                    } else {
                        Text("All Rooms")
                    }
                }
                if !rooms.isEmpty {
                    Divider()
                    ForEach(rooms) { room in
                        Button {
                            runRoomFilter = .room(room.id)
                        } label: {
                            if runRoomFilter == .room(room.id) {
                                Label(room.name, symbol: .checkmark)
                            } else {
                                Text(room.name)
                            }
                        }
                    }
                }
                if hasUnmatchedRoomRuns {
                    Divider()
                    Button {
                        runRoomFilter = .other
                    } label: {
                        if runRoomFilter == .other {
                            Label("Other / Deleted", symbol: .checkmark)
                        } else {
                            Text("Other / Deleted")
                        }
                    }
                }
            } label: {
                HStack(spacing: 4) {
                    Symbols.folder.image
                        .font(.caption2)
                    Text(runRoomFilterTitle)
                        .font(.caption.weight(.medium))
                        .lineLimit(1)
                    Symbols.chevronDown.image
                        .font(.caption2)
                }
                .foregroundStyle(runRoomFilter == .all ? Color.secondary : Color.accentColor)
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .accessibilityIdentifier("workflow-runs-room-filter")
        }
    }

    private func runStatusLabel(_ run: AgentWorkflowRunSummary) -> some View {
        let isRecovering = run.isRestartRecovering == true
        let needsApproval = run.pendingApprovalID != nil
        let awaitingReply = run.status == .running && run.awaitingStepCompletion == true
        let stalled = [.running, .finishing].contains(run.status) && run.stalledStep == true
        let waitingOnBackground = [.running, .finishing].contains(run.status) && run.waitingForBackgroundWork == true
        let (symbol, color, title): (Symbols, Color, String) = if isRecovering {
            (.arrowClockwise, .blue, "Recovering")
        } else if needsApproval {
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
        let highlighted = !isRecovering && (needsApproval || awaitingReply || stalled || run.status == .paused)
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
        let canRerun = allowRerun && (configurations?.items.contains { $0.id == run.definitionID } == true)
        return HStack {
            AgentWorkflowListLink(destination: destination, navigation: navigation, replacesDetail: selectionMode.isSplit) {
                Group {
                    if selectionMode.isSplit {
                        VStack(alignment: .leading, spacing: 4) {
                            HStack(spacing: 6) {
                                Text(run.name)
                                if let roomID = run.roomID {
                                    roomBadge(for: roomID, fallbackName: run.roomName)
                                }
                            }
                            runStatusLabel(run)
                            runAgentsLabel(run)
                            if endpoint.isConnected, let retry = run.automaticRetry {
                                AgentWorkflowRetryLabel(status: retry).font(.caption)
                            }
                            if let issue = run.issue {
                                Text(issue)
                                    .font(.caption)
                                    .foregroundStyle(run.isRestartRecovering == true ? Color.secondary : Color.orange)
                                    .lineLimit(2)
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
                                HStack(spacing: 6) {
                                    Text(run.name)
                                    if let roomID = run.roomID {
                                        roomBadge(for: roomID, fallbackName: run.roomName)
                                    }
                                }
                                runStatusLabel(run)
                                runAgentsLabel(run)
                                if endpoint.isConnected, let retry = run.automaticRetry {
                                    AgentWorkflowRetryLabel(status: retry).font(.caption)
                                }
                                if let issue = run.issue {
                                    Text(issue)
                                        .font(.caption)
                                        .foregroundStyle(run.isRestartRecovering == true ? Color.secondary : Color.orange)
                                        .lineLimit(2)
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
                    let request = StartRequest(definitionID: run.definitionID, expectedRevision: nil, sourceRunID: run.id)
                    if selectionMode.isSplit {
                        navigation.requestProtectedAction(targetRoute: endpoint.id) {
                            if isActive() {
                                starting = request
                            }
                        }
                    } else {
                        starting = request
                    }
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
        .tag(destination)
        .contextMenu {
            if canRerun {
                Button {
                    let request = StartRequest(definitionID: run.definitionID, expectedRevision: nil, sourceRunID: run.id)
                    if selectionMode.isSplit {
                        navigation.requestProtectedAction(targetRoute: endpoint.id) {
                            if isActive() {
                                starting = request
                            }
                        }
                    } else {
                        starting = request
                    }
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

    @ViewBuilder
    private func hostListSections(
        active: [AgentWorkflowRunSummary],
        history: [AgentWorkflowRunSummary],
        attentionCount: Int
    ) -> some View {
        if let deleteErrorMessage = deleteError {
            Section {
                HStack(alignment: .top, spacing: 8) {
                    Text(deleteErrorMessage)
                        .foregroundStyle(.red)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .accessibilityIdentifier("workflow-delete-error")
                    Button("Dismiss") { deleteError = nil }
                        .font(.caption)
                        .buttonStyle(.borderless)
                        .accessibilityIdentifier("workflow-delete-error-dismiss")
                }
            }
        }
        if let configurations {
            if !active.isEmpty {
                Section(attentionCount > 0 ? "Needs attention & active · \(active.count)" : "Active · \(active.count)") {
                    ForEach(active) { run in
                        runRow(run, hostID: configurations.hostID, allowRerun: false)
                    }
                }
            }
            Section("Configurations") {
                ForEach(filteredDefinitions) { definition in
                    let destination = AgentWorkflowNavigation.Destination.configuration(route: endpoint.id, hostID: configurations.hostID, id: definition.id)
                    HStack {
                        AgentWorkflowListLink(
                            destination: destination,
                            navigation: navigation,
                            replacesDetail: selectionMode.isSplit,
                            configurationPresentation: .quickStart
                        ) {
                            definitionLabel(definition)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .contentShape(Rectangle())
                        }
                        .accessibilityIdentifier("workflow-open-configuration-\(definition.id)")
                        Button {
                            if selectionMode.isSplit {
                                navigation.requestNavigation(
                                    to: [.host(endpoint.id), destination],
                                    source: .userSelection,
                                    configurationPresentation: .quickStart,
                                    focusTaskInput: true
                                )
                            } else {
                                starting = StartRequest(definitionID: definition.id, expectedRevision: definition.revision)
                            }
                        } label: { Label("Start workflow", symbol: .playFill).labelStyle(.iconOnly) }
                            .buttonStyle(.borderless)
                        #if os(iOS)
                            .frame(minWidth: 44, minHeight: 44)
                        #endif
                            .disabled(duplicating || !endpoint.isConnected)
                            .help("Start workflow")
                            .accessibilityIdentifier("workflow-quick-start-\(definition.id)")
                        Button { duplicate(definition) } label: { Label("Duplicate configuration", symbol: .docOnDoc).labelStyle(.iconOnly) }
                            .buttonStyle(.borderless)
                        #if os(iOS)
                            .frame(minWidth: 44, minHeight: 44)
                        #endif
                            .disabled(loading || deleting || duplicating || !endpoint.isConnected)
                            .help("Duplicate configuration")
                            .accessibilityIdentifier("workflow-duplicate-\(definition.id)")
                    }
                    .tag(destination)
                }
                if configurations.items.isEmpty {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("No workflow configurations yet. Create a custom workflow to get started.")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                        Button("New workflow") { openBlankDraft(hostID: configurations.hostID) }
                            .buttonStyle(.borderless)
                            .disabled(duplicating || !endpoint.isConnected || !endpoint.isSupported)
                            .accessibilityIdentifier("workflow-empty-blank")
                    }
                    .padding(.vertical, 4)
                } else if filteredDefinitions.isEmpty {
                    Text("No workflows match “\(searchQuery)”.").foregroundStyle(.secondary)
                }
            }
            if endpoint.supportsSchedules {
                schedulesSection(hostID: configurations.hostID)
            }
            Section {
                if runs == nil, loading {
                    ProgressView("Loading runs…")
                } else if history.isEmpty {
                    if active.isEmpty {
                        Text("No runs yet").foregroundStyle(.secondary)
                    } else {
                        Text("No completed runs yet").foregroundStyle(.secondary)
                    }
                } else if showingHistory {
                    ForEach(history) { run in
                        runRow(run, hostID: configurations.hostID, allowRerun: true)
                    }
                }
            } header: {
                HStack {
                    Text(history.isEmpty ? "History" : "History · \(history.count)")
                    Spacer()
                    if !selectionMode.isSplit {
                        runRoomFilterMenu
                    }
                    if !history.isEmpty {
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

    var body: some View {
        VStack(spacing: 0) {
            if selectionMode.isSplit {
                HStack(spacing: 8) {
                    Text(endpoint.name)
                        .font(.headline)
                        .lineLimit(1)
                    Spacer()
                    Button {
                        guard let hostID = configurations?.hostID else { return }
                        if navigation.blocksUserSidebarActions {
                            navigation.bringDetailToFront()
                            return
                        }
                        openBlankDraft(hostID: hostID)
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
                // Keep sidebar search inline so mounting/hiding Workflows inside
                // `NavigationSplitView` never mutates `NSWindow.toolbar`.
                HStack(spacing: 6) {
                    Symbols.magnifyingglass.image
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    TextField("Search by name or tag", text: $searchQuery)
                        .textFieldStyle(.plain)
                        .font(.subheadline)
                        .focused($isSearchFocused)
                        .accessibilityIdentifier("workflow-sidebar-search")
                    if !searchQuery.isEmpty {
                        Button {
                            searchQuery = ""
                        } label: {
                            Symbols.xmarkCircleFill.image
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Clear search")
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(.quaternary.opacity(0.6), in: RoundedRectangle(cornerRadius: CtrlxCornerRadius.xs, style: .continuous))
                .padding(.horizontal, 10)
                .padding(.bottom, 6)
                HStack(spacing: 6) {
                    Text("Runs:")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    runRoomFilterMenu
                    Spacer(minLength: 4)
                }
                .padding(.horizontal, 12)
                .padding(.bottom, 6)
                Divider()
            }
            let active = activeRuns
            let history = historyRuns
            let attentionCount = active.count {
                $0.pendingApprovalID != nil
                    || $0.awaitingStepCompletion == true
                    || $0.stalledStep == true
                    || ($0.status == .paused && $0.isRestartRecovering != true)
            }
            if selectionMode.isSplit {
                List(selection: Binding<AgentWorkflowNavigation.Destination?>(
                    get: { selectionMode.selectedDestination },
                    set: { destination in
                        guard let destination else { return }
                        navigation.requestNavigation(
                            to: [.host(endpoint.id), destination],
                            source: .userSelection
                        )
                    }
                )) {
                    hostListSections(active: active, history: history, attentionCount: attentionCount)
                }
            } else {
                List {
                    hostListSections(active: active, history: history, attentionCount: attentionCount)
                }
                .searchable(text: $searchQuery, prompt: "Search by name or tag")
                .navigationTitle(hostSwitcher != nil ? "Workflows" : endpoint.name)
            }
        }
        .toolbar {
            if let hostSwitcher, !selectionMode.isSplit {
                ToolbarItem(placement: .cancellationAction) {
                    Menu {
                        ForEach(hostSwitcher.endpoints) { candidate in
                            Button {
                                hostSwitcher.onSelect(candidate.id)
                            } label: {
                                let title = "\(candidate.name) · \(AgentWorkflowHostStatusText.shortLabel(for: candidate))"
                                if candidate.id == hostSwitcher.selectedRoute {
                                    Label(title, symbol: .checkmark)
                                } else {
                                    Text(title)
                                }
                            }
                        }
                    } label: {
                        HStack(spacing: 4) {
                            Text(endpoint.name).lineLimit(1)
                            Symbols.chevronDown.image.font(.caption2)
                        }
                    }
                    .accessibilityIdentifier("workflow-tab-host-picker")
                }
            }
            if !selectionMode.isSplit {
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        guard let hostID = configurations?.hostID else { return }
                        if navigation.blocksUserSidebarActions {
                            navigation.bringDetailToFront()
                            return
                        }
                        openBlankDraft(hostID: hostID)
                    } label: { Label("New workflow", symbol: .plus) }
                        .disabled(configurations == nil || duplicating || !endpoint.isConnected || !endpoint.isSupported)
                        .help("New workflow")
                        .accessibilityIdentifier("workflow-new-button")
                }
            }
        }
        .sheet(item: $editing, onDismiss: {
            navigation.unregisterInternalSheet(editorSheetID)
            if let request = savedForStart {
                savedForStart = nil
                if isActive() {
                    if selectionMode.isSplit {
                        navigation.requestProtectedAction(targetRoute: endpoint.id) {
                            if isActive() {
                                starting = request
                            }
                        }
                    } else {
                        starting = request
                    }
                }
            } else {
                navigation.flushQueuedExternalNavigationIfClean(promoteQueuedRemovedHostDraft: selectionMode.isSplit)
            }
            if isActive() {
                Task { await refresh() }
            }
        }) { draft in
            AgentWorkflowEditor(
                endpoint: endpoint,
                definition: draft.definition,
                isNew: true,
                createAgent: createAgent,
                existingConfigurations: configurations?.items ?? [],
                initialActiveRuns: runs,
                onStart: { savedForStart = StartRequest(definitionID: $0.id, expectedRevision: $0.revision) },
                initialBlank: draft.isBlank
            )
            .onAppear { navigation.registerInternalSheet(editorSheetID, route: endpoint.id, blocksAutoDismiss: true) }
        }
        .sheet(item: $starting, onDismiss: {
            navigation.flushQueuedExternalNavigationIfClean(promoteQueuedRemovedHostDraft: selectionMode.isSplit)
            if isActive() {
                Task { await refresh() }
            }
        }) { request in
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
        .onChange(of: navigation.internalSheetDismissToken(for: endpoint.id)) { _, _ in
            starting = nil
            editing = nil
            creatingSchedule = false
        }
        .sheet(isPresented: $creatingSchedule, onDismiss: {
            if isActive() {
                Task { await refresh() }
            }
        }) {
            if let hostID = configurations?.hostID {
                AgentScheduleEditorView(
                    endpoint: endpoint,
                    hostID: hostID,
                    hostTimeZoneID: scheduleHostTimeZoneID,
                    existing: nil,
                    onSaved: { saved in
                        var updated = schedules ?? []
                        updated.removeAll { $0.id == saved.id }
                        updated.insert(AgentScheduleSummary(saved), at: 0)
                        schedules = updated
                        scheduleHostTimeZoneID = saved.timeZoneID
                    }
                )
            }
        }
        .onDisappear {
            navigation.unregisterInternalSheet(editorSheetID)
            refreshBarrier.signalAll()
        }
        .confirmationDialog("Delete this run and its handoff history?", isPresented: $confirmingDelete, presenting: pendingDeletion) { run in
            Button("Delete run", role: .destructive) { delete(run) }
                .disabled(loading || deleting || !endpoint.isConnected)
                .accessibilityIdentifier("workflow-confirm-delete-run")
        } message: { _ in
            Text("The configuration and Agent tabs stay available.")
        }
        .refreshable {
            deleteError = nil
            await refresh()
        }
        .background {
            AgentWorkflowPollingDriver(
                isActive: isActive,
                canSkipImmediateRefresh: { configurations != nil && error == nil },
                lastSuccessfulRefreshAt: { lastSuccessfulRefreshAt },
                onDeactivate: {
                    if isSearchFocused {
                        isSearchFocused = false
                    }
                },
                refresh: { await refresh() }
            )
        }
    }

    private var filteredSchedules: [AgentScheduleSummary] {
        let items = schedules ?? []
        let query = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return items }
        return items.filter {
            $0.name.localizedStandardContains(query)
                || $0.targetTitle.localizedStandardContains(query)
                || $0.actionKindTitle.localizedStandardContains(query)
        }
    }

    @ViewBuilder
    private func schedulesSection(hostID: UUID) -> some View {
        Section {
            let items = filteredSchedules
            if schedules == nil && loading {
                ProgressView("Loading timers…")
            } else if items.isEmpty {
                if (schedules ?? []).isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("No timers yet. Schedule a tracked Agent message or Workflow run.")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                        Button("New timer") {
                            creatingSchedule = true
                        }
                        .buttonStyle(.borderless)
                        .disabled(!endpoint.isConnected)
                        .accessibilityIdentifier("workflow-empty-new-schedule")
                    }
                    .padding(.vertical, 4)
                } else {
                    Text("No timers match “\(searchQuery)”.").foregroundStyle(.secondary)
                }
            } else {
                ForEach(items) { item in
                    scheduleRow(item, hostID: hostID)
                }
            }
        } header: {
            HStack {
                let count = (schedules ?? []).count
                Text(count > 0 ? "Timers · \(count)" : "Timers")
                Spacer()
                Button {
                    creatingSchedule = true
                } label: {
                    Label("New timer", symbol: .plus).labelStyle(.iconOnly)
                }
                .buttonStyle(.borderless)
                .disabled(!endpoint.isConnected)
                .help("New timer")
                .accessibilityIdentifier("workflow-new-schedule-button")
            }
        }
        .accessibilityIdentifier("workflow-timers-section")
    }

    private func scheduleRow(_ item: AgentScheduleSummary, hostID: UUID) -> some View {
        let destination = AgentWorkflowNavigation.Destination.schedule(route: endpoint.id, hostID: hostID, id: item.id)
        return HStack {
            AgentWorkflowListLink(destination: destination, navigation: navigation, replacesDetail: selectionMode.isSplit) {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        Symbols.clockCircle.image
                            .font(.caption)
                            .foregroundStyle(item.needsReconfirmation ? Color.orange : (item.enabled ? Color.accentColor : Color.secondary))
                        Text(item.name)
                            .lineLimit(1)
                    }
                    Text("\(item.actionKindTitle): \(item.targetTitle)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    HStack(spacing: 6) {
                        if item.needsReconfirmation {
                            Text("Paused · Re-confirm")
                                .foregroundStyle(.orange)
                        } else if item.inFlightPhase == .deferredWaiting {
                            Text("Deferred retry")
                                .foregroundStyle(.orange)
                        } else if item.inFlightPhase == .dispatched {
                            Text("Running")
                                .foregroundStyle(.blue)
                        } else if item.enabled {
                            if let next = item.nextRunAt {
                                Text("Next: \(AgentScheduleDateFormatting.format(next, timeZoneID: item.timeZoneID))")
                            } else {
                                Text("Enabled")
                            }
                        } else {
                            Text("Disabled")
                        }
                        if let outcome = item.lastOutcome {
                            Text("· \(outcome.title)")
                        }
                    }
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .accessibilityIdentifier("workflow-open-schedule-\(item.id)")

            Button {
                runScheduleNow(item, hostID: hostID)
            } label: {
                Label("Run timer now", symbol: .playFill).labelStyle(.iconOnly)
            }
            .buttonStyle(.borderless)
            #if os(iOS)
                .frame(minWidth: 44, minHeight: 44)
            #endif
            .disabled(!endpoint.isConnected || !item.enabled || item.needsReconfirmation || item.inFlightPhase != nil || runningScheduleID == item.id)
            .help("Run timer now")
            .accessibilityIdentifier("workflow-run-schedule-\(item.id)")
        }
        .tag(destination)
    }

    private func runScheduleNow(_ item: AgentScheduleSummary, hostID: UUID) {
        guard runningScheduleID == nil else { return }
        runningScheduleID = item.id
        Task {
            defer { runningScheduleID = nil }
            do {
                let response = try await endpoint.requestSchedule(
                    .runNow(id: item.id, expectedRevision: item.revision),
                    hostID: hostID
                )
                if let updated = response.schedule {
                    var list = schedules ?? []
                    if let idx = list.firstIndex(where: { $0.id == updated.id }) {
                        list[idx] = AgentScheduleSummary(updated)
                    }
                    schedules = list
                }
            } catch {
                self.deleteError = error.localizedDescription
            }
        }
    }

    private func openBlankDraft(hostID: UUID) {
        if selectionMode.isSplit, navigation.blocksUserSidebarActions {
            navigation.bringDetailToFront()
            return
        }
        editing = EditorDraft(
            definition: .init(name: "", hostID: hostID, nodes: [], edges: [], entryNodeID: UUID()),
            isBlank: true
        )
    }

    @discardableResult
    private func refresh() async -> Bool {
        while loading || deleting || duplicating {
            await refreshBarrier.wait()
            guard !Task.isCancelled else { return false }
        }
        guard isActive() else { return false }
        loading = true
        defer {
            loading = false
            refreshBarrier.signalAll()
        }
        do {
            if let knownHostID = configurations?.hostID {
                async let savedTask = endpoint.configurations(hostID: knownHostID)
                async let historyTask = endpoint.runs(hostID: knownHostID)
                let saved = try await savedTask
                try Task.checkCancellation()
                configurations = saved
                error = nil
                let history = try await historyTask
                try Task.checkCancellation()
                runs = history
                if endpoint.supportsSchedules {
                    if let scheduleResp = try? await endpoint.requestSchedule(.list, hostID: knownHostID) {
                        try Task.checkCancellation()
                        schedules = scheduleResp.schedules ?? []
                        scheduleHostTimeZoneID = scheduleResp.hostTimeZoneID
                    }
                } else {
                    schedules = nil
                }
                lastSuccessfulRefreshAt = .now
            } else {
                let saved = try await endpoint.configurations(hostID: nil)
                try Task.checkCancellation()
                configurations = saved
                error = nil
                let history = try await endpoint.runs(hostID: saved.hostID)
                try Task.checkCancellation()
                runs = history
                if endpoint.supportsSchedules {
                    if let scheduleResp = try? await endpoint.requestSchedule(.list, hostID: saved.hostID) {
                        try Task.checkCancellation()
                        schedules = scheduleResp.schedules ?? []
                        scheduleHostTimeZoneID = scheduleResp.hostTimeZoneID
                    }
                } else {
                    schedules = nil
                }
                lastSuccessfulRefreshAt = .now
            }
            return true
        } catch {
            guard !Task.isCancelled else { return false }
            if isActive() {
                self.error = error.localizedDescription
            }
            return true
        }
    }

    private func deleteButton(_ run: AgentWorkflowRunSummary) -> some View {
        Button(role: .destructive) {
            if selectionMode.isSplit, navigation.blocksUserSidebarActions {
                navigation.bringDetailToFront()
                return
            }
            pendingDeletion = run
            confirmingDelete = true
        } label: { Label("Delete run", symbol: .trash) }
            .disabled(loading || deleting || duplicating || !endpoint.isConnected)
    }

    private func duplicate(_ definition: AgentWorkflowDefinitionSummary) {
        if selectionMode.isSplit, navigation.blocksUserSidebarActions {
            navigation.bringDetailToFront()
            return
        }
        guard isActive(), !loading, !deleting, !duplicating, let hostID = configurations?.hostID else { return }
        let path = navigation.path
        duplicating = true
        Task {
            defer {
                duplicating = false
                refreshBarrier.signalAll()
            }
            do {
                let source = try await endpoint.request(.definition(definition.id), hostID: hostID)
                guard isActive(), navigation.path == path else { return }
                if selectionMode.isSplit, navigation.blocksUserSidebarActions {
                    navigation.bringDetailToFront()
                    return
                }
                guard let original = source.definition else { throw AgentWorkflowError("The configuration is unavailable.") }
                editing = EditorDraft(definition: original.duplicated(), isBlank: false)
                error = nil
            } catch {
                guard isActive() else { return }
                self.error = error.localizedDescription
            }
        }
    }

    private func delete(_ run: AgentWorkflowRunSummary) {
        guard isActive(), !loading, !deleting, !duplicating, let hostID = configurations?.hostID else { return }
        deleteError = nil
        deleting = true
        Task {
            defer {
                deleting = false
                refreshBarrier.signalAll()
            }
            do {
                _ = try await endpoint.request(.deleteRun(run.id, expectedRevision: run.revision), hostID: hostID)
                runs?.removeAll { $0.id == run.id }
                if navigation.path.last == .run(route: endpoint.id, hostID: hostID, id: run.id) {
                    navigation.applyNavigationImmediately(to: [.host(endpoint.id)])
                }
                deleteError = nil
                error = nil
            } catch {
                deleteError = error.localizedDescription
                if !isActive() {
                    // Force a fresh reload upon returning to Workflows so stale run
                    // revisions refresh immediately while preserving `deleteError`.
                    lastSuccessfulRefreshAt = nil
                }
            }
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
    var onBackToQuickStart: (() -> Void)?
    var onDeleted: (() -> Void)?
    @Environment(\.dismiss) private var dismiss
    @State private var definition: AgentWorkflowDefinition?
    @State private var definitionReload = 0
    @State private var detailVisible = false
    @State private var attachments: [UUID: AgentWorkflowAttachment]?
    @State private var attachmentReads: [Set<UUID>: Task<[UUID: AgentWorkflowAttachment], Error>] = [:]
    @State private var editing: AgentWorkflowDefinition?
    @State private var duplicating: AgentWorkflowDefinition?
    @State private var editorSheetID = UUID()
    @State private var duplicateSheetID = UUID()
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
                    if definition.isReadOnlyBuiltIn {
                        LabeledContent("Configuration", value: "Built-in · read-only")
                        Text("Updates automatically with CtrlX. Duplicate to customize.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Text(verbatim: definition.initialInput.text).textSelection(.enabled)
                    if let targetDir = definition.normalizedWorkingDirectoryInput {
                        LabeledContent("Target folder", value: targetDir)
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
                                Text(resolved ?? "\(launchSpec.destination.title) (folder resolved on Host)")
                                    .font(.caption)
                                    .foregroundStyle(differs ? Color.orange : Color.secondary)
                            } else if definition.agentTargets?[participant.id] == nil {
                                Text("Configured at start").font(.caption).foregroundStyle(.secondary)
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
                    Button("Start workflow…") {
                        if let onBackToQuickStart {
                            onBackToQuickStart()
                        } else {
                            showingStart = true
                        }
                    }
                    .disabled(busy || !endpoint.isConnected)
                } footer: {
                    Text("Starting authorizes these Agents to exchange task results. Steps with finish permission can request completion. Other instances receive no access.")
                }
                if !definition.isReadOnlyBuiltIn {
                    Section {
                        Button("Delete configuration", role: .destructive) { confirmingDelete = true }
                            .disabled(busy || !endpoint.isConnected)
                    }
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
            if let onBackToQuickStart {
                ToolbarItem(placement: .automatic) {
                    Button("Quick Start") { onBackToQuickStart() }
                        .accessibilityIdentifier("workflow-back-to-quick-start")
                }
            }
            if definition?.isReadOnlyBuiltIn == true {
                ToolbarItem(placement: .primaryAction) {
                    Button("Duplicate") {
                        duplicating = definition?.duplicated()
                    }
                    .disabled(definition == nil || busy || !endpoint.isConnected)
                    .accessibilityIdentifier("workflow-duplicate-configuration")
                }
            } else {
                ToolbarItem(placement: .primaryAction) {
                    Button("Edit") { editing = definition }.disabled(definition == nil || busy || !endpoint.isConnected)
                        .accessibilityIdentifier("workflow-edit-configuration")
                }
            }
        }
        .sheet(item: $editing, onDismiss: {
            navigation.unregisterInternalSheet(editorSheetID)
            editorDismissed()
            navigation.flushQueuedExternalNavigationIfClean()
        }) { draft in
            AgentWorkflowEditor(
                endpoint: endpoint, definition: draft, isNew: false, createAgent: createAgent, initialInstances: instances,
                readInstances: readInstances, readAttachments: { try await readAttachments(draft.attachmentIDs) }
            )
            .onAppear { navigation.registerInternalSheet(editorSheetID, route: endpoint.id, blocksAutoDismiss: true) }
        }
        .sheet(item: $duplicating, onDismiss: {
            navigation.unregisterInternalSheet(duplicateSheetID)
            navigation.flushQueuedExternalNavigationIfClean()
        }) { draft in
            AgentWorkflowEditor(
                endpoint: endpoint,
                definition: draft,
                isNew: true,
                createAgent: createAgent,
                initialInstances: instances,
                readInstances: readInstances
            )
            .onAppear { navigation.registerInternalSheet(duplicateSheetID, route: endpoint.id, blocksAutoDismiss: true) }
        }
        .sheet(isPresented: $showingStart, onDismiss: {
            navigation.flushQueuedExternalNavigationIfClean()
        }) {
            AgentWorkflowStartView(endpoint: endpoint, hostID: hostID, definitionID: definitionID, createAgent: createAgent, navigation: navigation, openAgent: openAgent)
        }
        .onChange(of: navigation.internalSheetDismissToken(for: endpoint.id)) { _, _ in
            editing = nil
            duplicating = nil
            showingStart = false
        }
        .confirmationDialog("Delete this configuration?", isPresented: $confirmingDelete) {
            if let definition, !definition.isReadOnlyBuiltIn {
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
            navigation.unregisterInternalSheet(editorSheetID)
            navigation.unregisterInternalSheet(duplicateSheetID)
            if editing == nil, duplicating == nil {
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
            } else if let roleID = node.agentInstanceID, definition.agentTargets?[roleID] == nil {
                if let role = definition.agents.first(where: { $0.id == roleID }) {
                    Text(role.name).font(.caption).foregroundStyle(.secondary)
                }
                Text("Configured at start")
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

/// Non-observed barrier allowing an incoming refresh to wait for an unwinding
/// cancelled refresh or mutation before starting immediately without stalling
/// for a full polling interval.
@MainActor
final private class AgentWorkflowRefreshBarrier {
    private var waiters: [UUID: CheckedContinuation<Void, Never>] = [:]

    func wait() async {
        let id = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if Task.isCancelled {
                    continuation.resume()
                    return
                }
                waiters[id] = continuation
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.resumeWaiter(id)
            }
        }
    }

    func signalAll() {
        let current = waiters
        waiters.removeAll()
        for continuation in current.values {
            continuation.resume()
        }
    }

    private func resumeWaiter(_ id: UUID) {
        waiters.removeValue(forKey: id)?.resume()
    }
}

/// Drives periodic Workflows host refreshes in its own observation scope so
/// toggling sidebar visibility or scene phase never invalidates `AgentWorkflowHostView.body`.
@MainActor
private struct AgentWorkflowPollingDriver: View {
    private struct PollingKey: Equatable {
        let scenePhase: ScenePhase
        let isActive: Bool
    }

    @Environment(\.scenePhase) private var scenePhase
    let isActive: () -> Bool
    let canSkipImmediateRefresh: () -> Bool
    let lastSuccessfulRefreshAt: () -> ContinuousClock.Instant?
    let onDeactivate: () -> Void
    let refresh: () async -> Bool

    var body: some View {
        let active = isActive()
        Color.clear
            .frame(width: 0, height: 0)
            .onChange(of: active) { _, nowActive in
                if !nowActive {
                    onDeactivate()
                }
            }
            .task(id: PollingKey(scenePhase: scenePhase, isActive: active)) {
                guard scenePhase == .active, active else { return }
                if canSkipImmediateRefresh(), let last = lastSuccessfulRefreshAt() {
                    let elapsed = last.duration(to: .now)
                    if elapsed < .seconds(5) {
                        do { try await Task.sleep(for: .seconds(5) - elapsed) } catch { return }
                    }
                }
                while !Task.isCancelled {
                    let completed = await refresh()
                    guard !Task.isCancelled, isActive() else { return }
                    if !completed {
                        await Task.yield()
                        continue
                    }
                    do { try await Task.sleep(for: .seconds(5)) } catch { return }
                }
            }
    }
}
