import CtrlxServerCore
import CtrlxServerWorkflows
import CtrlxServerRuntime
import AppKit
import CtrlxCommon
import CtrlxNetworking
import CtrlxPluginProtocol
import SwiftUI

@MainActor
public struct MacOrbiePanelView: View {
    @Environment(AppCoordinator.self) private var coordinator
    @Environment(\.openWindow) private var openWindow
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private var selectedID: String? {
        get { coordinator.orbiePanel.selectedChatID }
        nonmutating set { coordinator.orbiePanel.selectedChatID = newValue }
    }

    @State private var query = ""
    @State private var notice: String?
    @State private var interruptedAttachmentNotice: String?
    @State private var interruptedAttachmentNavigationID: UUID?
    @State private var originalRequestID: UUID?
    @State private var refreshRevision = 0
    @State private var showsSwitcher = false
    @State private var orbitersSheet: OrbiterManagerRoute?
    @State private var retryingStartup = false
    @State private var showsSidebar = true
    @State private var creation: NewAgentTabConfiguration?
    @State private var confirmsRebuild = false
    @State private var latestSnapshot: OrbieChatSnapshot?
    @State private var filePresenter = MacOrbieFilePresenter()
    private let remoteEndpointProvider: @MainActor (PairedHost, ViewerConnectionManager) -> OrbieChatEndpoint

    public init() {
        self.remoteEndpointProvider = { .remote($0, manager: $1) }
    }

    init(remoteEndpointProvider: @escaping @MainActor (PairedHost, ViewerConnectionManager) -> OrbieChatEndpoint) {
        self.remoteEndpointProvider = remoteEndpointProvider
    }

    private var selectedHostID: String {
        coordinator.orbiePanel.selectedHostID
    }

    private var hostItems: [OrbieChatSidebar.HostItem] {
        let local = OrbieChatSidebar.HostItem(
            id: OrbiePanelController.localHostID,
            title: "This Mac",
            statusColor: .green,
            isLocal: true
        )
        let remote = coordinator.settings.pairedHosts.map { host in
            OrbieChatSidebar.HostItem(
                id: host.id,
                title: host.displayName(showUsername: coordinator.settings.hasDuplicateHostName(for: host)),
                statusColor: hostStatusColor(for: host),
                isLocal: false
            )
        }
        return [local] + remote
    }

    private func hostStatusColor(for host: PairedHost) -> Color {
        guard let connection = coordinator.viewerConnectionManager?.connection(for: host.id) else { return .gray }
        if connection.hostSubscriptionInactive || connection.versionMismatch != nil {
            return .orange
        }
        if connection.isHostConnected {
            return .green
        }
        if connection.isRelayConnected {
            return .yellow
        }
        return .red
    }

    private var record: OrbiterRecord? {
        selectedID.flatMap { coordinator.orbiters?.record(forChatID: $0) }
    }

    private var conversationID: String {
        record?.id ?? selectedID ?? OrbieChatWire.mainConversation
    }

    private var title: String {
        selectedID == nil ? "Orbie" : record?.title ?? "Unavailable Orbiter"
    }

    private var openTabTitle: String {
        selectedID == nil ? "Open Orbie Tab" : "Open Orbiter Tab"
    }

    private var instance: AgentWorkflowInstance? {
        if selectedID == nil {
            return coordinator.orbie?.instance
        }
        return record.flatMap { coordinator.orbiters?.currentInstance($0) }
    }

    private var switchingModel: Bool {
        coordinator.agentModelSwitches.isSwitching(hostID: nil, instance: instance)
    }

    private var conversations: [OrbieChatSidebar.Item] {
        [.init(id: OrbieChatWire.mainConversation, title: "Orbie")] + (coordinator.orbiters?.contacts ?? []).map {
            .init(
                id: $0.id,
                title: $0.title,
                detail: $0.bot?.kind == .vocabulary ? "Built-in · Vocabulary" : $0.directory,
                icon: $0.bot?.icon,
                isDisabled: $0.bot?.effectiveState == .disabled
            )
        }
    }

    private var status: OrbiePanelStatus {
        if let startupIssue {
            return .startupFailed(startupIssue)
        }
        if coordinator.orbie?.record?.enabled == false {
            return .disabled
        }
        if selectedID == nil {
            return coordinator.orbie?.panelStatus ?? .loading
        }
        guard let record, let service = coordinator.orbiters else {
            return .unavailable("Choose another conversation or open Orbiters to find the saved conversation.")
        }
        return service.panelStatus(record)
    }

    private var operationBusy: Bool {
        switchingModel || retryingStartup || (selectedID == nil ? coordinator.orbie?.isBusy ?? (startupIssue == nil) : coordinator.orbiters?.isBusy ?? (startupIssue == nil))
    }

    private var availability: String? {
        if selectedID == nil {
            return coordinator.orbie?.availability ?? (coordinator.orbie == nil ? "Loading…" : nil)
        }
        guard let record, let service = coordinator.orbiters else { return "Orbiter unavailable" }
        return service.availability(record)
    }

    private var canOpenTerminal: Bool {
        if selectedID == nil {
            return coordinator.orbie?.record?.creation?.pane != nil && coordinator.orbie?.tabClosed != true
        }
        guard let record, let id = record.agentID else { return false }
        return record.pane != nil && coordinator.orbiters?.closedAgents.contains(id) != true
    }

    private var canRestore: Bool {
        guard coordinator.orbie?.record?.enabled == true else { return false }
        if selectedID == nil {
            return coordinator.orbie?.canRestore == true
        }
        guard let record, let id = record.agentID else { return false }
        return instance == nil && coordinator.orbiters?.restoringAgents.contains(id) != true
    }

    private var tabClosed: Bool {
        if selectedID == nil {
            return coordinator.orbie?.tabClosed == true
        }
        return record?.agentID.map { coordinator.orbiters?.closedAgents.contains($0) == true } ?? false
    }

    private var pending: AgentMessage? {
        let recent = selectedID == nil ? coordinator.orbie?.messages : coordinator.orbiters?.messages
        return recent?.last { $0.isPending && $0.agentID == instance?.agentID }
    }

    private var serviceIssue: String? {
        (selectedID == nil ? coordinator.orbie?.issue ?? coordinator.orbie?.legacyIssue : coordinator.orbiters?.issue ?? record?.collectionIssue ?? record?.scheduleIssue) ?? coordinator.orbieSessionPlacementIssue
    }

    private var startupIssue: String? {
        guard selectedID == nil ? coordinator.orbie == nil : coordinator.orbiters == nil else { return nil }
        return coordinator.agentWorkflowStartupError
    }

    private var endpoint: OrbieChatEndpoint {
        coordinator.orbieChatEndpoint(takeOrigin: { coordinator.orbiePanel.takeOrigin() })
    }

    private var isServiceReady: Bool {
        coordinator.orbie?.record != nil && (selectedID == nil || record != nil)
    }

    private var paginationBinding: Binding<ChatPaginationState> {
        Binding(
            get: { coordinator.orbiePanel.pagination },
            set: { coordinator.orbiePanel.pagination = $0 }
        )
    }

    private var localRefreshKey: String {
        let enabled = coordinator.orbie?.record?.enabled ?? false
        let creationID = selectedID == nil ? coordinator.orbie?.record?.creation?.id : record?.creation?.id
        let restoring = selectedID == nil ? (coordinator.orbie?.isRestoring ?? false) : (record?.agentID.map { coordinator.orbiters?.restoringAgents.contains($0) == true } ?? false)
        let hasPending = selectedID == nil ? (coordinator.orbie?.hasPendingMessage ?? false) : (pending != nil)
        let botRevision = record?.bot.map { String($0.revision) } ?? ""
        return "\(conversationID)|\(enabled)|\(creationID?.uuidString ?? "")|\(botRevision)|\(restoring)|\(tabClosed)|\(hasPending)|\(availability ?? "")"
    }

    private var hasInlineForm: Bool {
        latestSnapshot?.chat?.form != nil || latestSnapshot?.chat?.questionForms?.isEmpty == false
    }

    public var body: some View {
        VStack(spacing: 0) {
            Group {
                if selectedHostID != OrbiePanelController.localHostID {
                    if
                        let host = coordinator.settings.pairedHosts.first(where: { $0.id == selectedHostID }),
                        let manager = coordinator.viewerConnectionManager {
                        RemoteOrbieConversation(
                            host: host,
                            target: .init(
                                pairID: host.id,
                                conversationID: coordinator.orbiePanel.selectedChatID ?? OrbieChatWire.mainConversation,
                                hostID: coordinator.orbiePanel.selectedExpectedHostUUID
                            ),
                            manager: manager,
                            endpoint: remoteEndpointProvider(host, manager),
                            hosts: hostItems,
                            selectHost: selectHost,
                            externalIsVisible: coordinator.orbiePanel.isVisible,
                            usesHiddenTitleBar: true,
                            onAttachmentInterrupted: recordInterruptedAttachment,
                            onConversationSwitch: clearInterruptedAttachmentNotice,
                            onRemoteEditingChange: { [weak orbiePanel = coordinator.orbiePanel] active, token in
                                orbiePanel?.setRemoteEditing(active, hostID: host.id, token: token)
                            },
                            onDismiss: { coordinator.orbiePanel.dismiss(restoreFocus: true) }
                        )
                        .id("\(host.id):\(coordinator.orbiePanel.navigationID)")
                    } else {
                        unpairedHostView
                    }
                } else {
                    localBody
                }
            }
            if let interruptedAttachmentNotice {
                HStack(spacing: 8) {
                    Text(interruptedAttachmentNotice)
                        .font(.caption)
                        .foregroundStyle(.red)
                        .textSelection(.enabled)
                    Spacer(minLength: 4)
                    Button {
                        clearInterruptedAttachmentNotice()
                    } label: {
                        Symbols.xmark.image
                            .font(.caption2)
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel("Dismiss attachment notice")
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
                .background(.quaternary.opacity(0.45))
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("orbie-panel-attachment-interrupted")
            }
        }
        .frame(minWidth: 520, minHeight: 480)
        .tint(OrbieChatStyle.accent)
        .background(.background)
        .background(OrbiePanelWindowAttachment(controller: coordinator.orbiePanel))
        .macAgentReplyReadWindowGate()
        .onChange(of: coordinator.orbiePanel.navigationID) {
            if interruptedAttachmentNavigationID != coordinator.orbiePanel.navigationID {
                clearInterruptedAttachmentNotice()
            }
        }
        .onChange(of: coordinator.orbiePanel.isVisible) { _, visible in
            if !visible {
                clearInterruptedAttachmentNotice()
            }
        }
    }

    private var unpairedHostView: some View {
        ContentUnavailableView {
            Label("Host Unavailable", symbol: .exclamationmarkTriangle)
        } description: {
            Text("This remote Host is no longer paired.")
        } actions: {
            Button("Switch to This Mac") {
                selectHost(OrbiePanelController.localHostID)
            }
        }
        .onExitCommand { coordinator.orbiePanel.dismiss(restoreFocus: true) }
    }

    private var localBody: some View {
        GeometryReader { geometry in
            HStack(spacing: 0) {
                let sidebarVisible = showsSidebar && geometry.size.width >= 840
                if sidebarVisible {
                    OrbieChatSidebar(
                        items: conversations,
                        selection: selectedID ?? OrbieChatWire.mainConversation,
                        select: { selectAgent($0 == OrbieChatWire.mainConversation ? nil : $0) },
                        hosts: hostItems,
                        selectedHostID: OrbiePanelController.localHostID,
                        selectHost: selectHost,
                        create: coordinator.orbie?.record?.enabled == true ? { showOrbiters(.create) } : nil,
                        manage: coordinator.orbie?.record != nil ? { showOrbiters() } : nil,
                        topTitlebarClearance: 28
                    )
                    .transition(reduceMotion ? .opacity : .move(edge: .leading).combined(with: .opacity))
                }
                VStack(spacing: 0) {
                    header(sidebarAvailable: geometry.size.width >= 840, sidebarVisible: sidebarVisible)
                    if isServiceReady {
                        OrbieChatShell(
                            endpoint: endpoint,
                            conversationID: conversationID,
                            expectedHostID: coordinator.agentRuntimeCatalog?.hostID ?? coordinator.orbie?.interaction.catalog.hostID,
                            expectedCreationID: selectedID == nil ? coordinator.orbie?.record?.creation?.id : record?.creation?.id,
                            expectedInstance: instance,
                            title: title,
                            drafts: coordinator.localOrbieDrafts,
                            modelSwitchHostID: nil,
                            pagination: paginationBinding,
                            isVisible: coordinator.orbiePanel.isVisible,
                            isActive: true,
                            autoFocus: true,
                            focusEnabled: !showsSwitcher && orbitersSheet == nil && creation == nil,
                            draftAccessibilityID: "orbie-panel-draft",
                            sendAccessibilityID: "orbie-panel-send",
                            originalRequestID: originalRequestID,
                            pendingLatestRequestID: coordinator.orbiePanel.latestHistoryRequestID,
                            refreshRevision: refreshRevision,
                            hasEmptyState: true,
                            paneForInstance: { $0.flatMap { coordinator.windowManager.paneStates[$0.paneID] } },
                            acknowledge: { coordinator.acknowledgeLocalAgentReply($0) },
                            openTerminal: openTerminal,
                            openFileReference: { id, path, state, negotiation in
                                filePresenter.request = .init(
                                    conversationID: state.conversationID,
                                    hostID: state.hostID,
                                    messageID: id,
                                    path: path,
                                    negotiated: negotiation.isNegotiated
                                )
                            },
                            loadArtifact: { id, path, kind, state, negotiation, reader in
                                try await filePresenter.loadArtifact(
                                    endpoint: endpoint,
                                    coordinator: coordinator,
                                    messageID: id,
                                    path: path,
                                    kind: kind,
                                    snapshot: state,
                                    negotiation: negotiation,
                                    reader: reader
                                )
                            },
                            onSnapshot: { state in
                                latestSnapshot = state
                            },
                            onConversationRedirect: { canonical in
                                if selectedID != nil, selectedID != canonical {
                                    coordinator.orbiePanel.resolveSelectedChatID(canonical)
                                }
                            },
                            onLatestPageLoaded: { requestID in
                                coordinator.orbiePanel.completeLatestHistoryRequest(requestID)
                            },
                            onRoleAction: handleRoleAction,
                            onOpenWorkflow: { hostID, runID in
                                coordinator.orbiePanel.dismiss(restoreFocus: false)
                                coordinator.openMainWorkflows(
                                    path: [.host("local"), .run(route: "local", hostID: hostID, id: runID)],
                                    source: .userSelection,
                                    openWindow: openWindow
                                )
                            },
                            onAttachmentInterrupted: recordInterruptedAttachment,
                            onDismiss: dismissOrCloseMenu,
                            statusCard: { _ in statusAndNotices },
                            emptyState: { _ in
                                if let bot = record?.bot {
                                    VStack(spacing: 10) {
                                        Text(bot.icon).font(.largeTitle)
                                        Text(bot.name).font(.headline)
                                        Text(bot.instructions).lineLimit(4).multilineTextAlignment(.center).foregroundStyle(.secondary)
                                        if bot.kind == .vocabulary {
                                            Text("Send /collect followed by comma-separated words.").font(.callout).textSelection(.enabled)
                                        }
                                    }.padding(24).frame(maxWidth: .infinity, maxHeight: .infinity)
                                } else {
                                    Spacer(minLength: 0)
                                }
                            }
                        )
                        .id(conversationID)
                        .accessibilityElement(children: .contain)
                        .accessibilityIdentifier("orbie-panel-conversation")
                    } else {
                        VStack(spacing: 12) {
                            statusAndNotices
                            if selectedID != nil, record == nil {
                                Button("Back to Orbie") { selectAgent(nil) }
                                    .controlSize(.small)
                            }
                            Spacer(minLength: 0)
                        }
                        .padding(.top, 12)
                    }
                }
            }
        }
        .environment(\.agentModelSwitches, coordinator.agentModelSwitches)
        .environment(\.agentChatQuickPhrases, coordinator.settings.quickPhrases)
        .environment(\.agentChatVoiceCorrection, coordinator.settings.voiceCorrection)
        .onExitCommand { dismissOrCloseMenu() }
        .onChange(of: localRefreshKey) {
            refreshRevision += 1
        }
        .onChange(of: coordinator.orbiePanel.navigationID) {
            notice = nil
            showsSwitcher = false
            orbitersSheet = nil
        }
        .onChange(of: coordinator.orbiePanel.isVisible) { _, visible in
            if !visible {
                showsSwitcher = false
            }
        }
        .onChange(of: [selectedID, record?.id], initial: true) {
            if let id = record?.id, id != selectedID {
                coordinator.orbiePanel.resolveSelectedChatID(id)
            }
            latestSnapshot = nil
        }
        .task(id: "\(coordinator.orbie?.record?.hostID.uuidString ?? ""):\(coordinator.orbiters?.agents.count ?? 0)") {
            await coordinator.configureLocalOrbieDrafts()
        }
        .task(id: filePresenter.request) {
            guard let request = filePresenter.request else { return }
            do {
                notice = nil
                try await filePresenter.open(request, endpoint: endpoint, coordinator: coordinator, openWindow: openWindow)
            } catch is CancellationError { }
            catch { notice = error.localizedDescription }
        }
        .onChange(of: coordinator.showsOrbitersRequested, initial: true) { _, requested in
            if requested {
                showOrbiters()
                coordinator.showsOrbitersRequested = false
            }
        }
        .sheet(item: $filePresenter.files) { AgentMaterialFilesView(files: $0) }
        .sheet(item: $filePresenter.artifact, onDismiss: { filePresenter.handlePreviewDismissed() }) { preview in
            TerminalArtifactPreviewSheet(preview: preview) { link in
                filePresenter.scheduleAfterPreview(link)
            }
        }
        .sheet(item: $creation) {
            NewAgentTabPanel(configuration: $0, destinationDescription: "Choose the engine and Provider for Orbie.", title: "Create Orbie")
        }
        .confirmationDialog("Detach the old Orbie binding?", isPresented: $confirmsRebuild) {
            Button("Set Up Orbie Again") {
                perform {
                    await coordinator.orbie?.resetBinding()
                    refreshRevision += 1
                }
            }
        } message: { Text("Orbie’s existing tab, messages and files will be kept. You can create a new Orbie afterward.") }
        .sheet(item: $orbitersSheet, onDismiss: { refreshRevision += 1 }) { route in
            if let hostID = coordinator.orbie?.record?.hostID {
                OrbiterBotManager(
                    route: route,
                    hostID: hostID,
                    endpoint: coordinator.localBotEndpoint,
                    drafts: coordinator.localOrbieDrafts,
                    draftHost: "local",
                    currentConversationID: conversationID,
                    directorySource: coordinator.workflowAgentDirectorySource
                ) { id in
                    selectAgent(id == OrbieChatWire.mainConversation ? nil : id)
                    refreshRevision += 1
                }
            }
        }
    }

    @ViewBuilder
    private var statusAndNotices: some View {
        let hidesPromptStatus = status == .awaitingHuman && hasInlineForm
        if status != .ready, status != .working, status != .confirming, status != .verifying, !hidesPromptStatus {
            statusCard.padding(.horizontal, 20).padding(.vertical, 10)
        }
        if let notice {
            Text(notice).font(.caption).foregroundStyle(.red).textSelection(.enabled).padding(.horizontal, 20).padding(.vertical, 8)
        } else if let issue = serviceIssue {
            DisclosureGroup("Details") {
                Text(issue).textSelection(.enabled).font(.caption)
                if coordinator.orbieSessionPlacementIssue != nil {
                    Button("Retry Grouping") { Task { await coordinator.refreshOrbieSessionPlacement() } }
                }
            }
            .foregroundStyle(.secondary).padding(.horizontal, 20)
        }
    }

    private func header(sidebarAvailable: Bool, sidebarVisible: Bool) -> some View {
        HStack(spacing: 12) {
            if sidebarAvailable {
                Button {
                    CtrlxMotion.withAnimation(.snappy, reduceMotion: reduceMotion) {
                        showsSidebar.toggle()
                    }
                } label: { Label("Toggle conversations", symbol: .sidebarLeft) }
                    .labelStyle(.iconOnly).buttonStyle(.ctrlxToolbarIcon)
            }
            Button {
                showsSwitcher.toggle()
            } label: {
                HStack(spacing: 6) {
                    OrbieChatIdentity(
                        title: title,
                        subtitle: hostItems.count > 1 ? "This Mac · \(status.title)" : status.title,
                        isOrbiter: selectedID != nil,
                        icon: record?.bot?.icon
                    )
                    Symbols.chevronDown.image.font(.caption2).foregroundStyle(.secondary)
                }
            }.buttonStyle(.ctrlxPressable(pressedScale: 0.98, showsHoverHighlight: true, cornerRadius: CtrlxCornerRadius.sm))
                .help("Switch Orbie or Orbiter").accessibilityIdentifier("orbie-panel-switcher")
                .popover(isPresented: $showsSwitcher, arrowEdge: .bottom) { switcher }
            Spacer(minLength: 0)
            if let record, record.bot != nil {
                Button { showOrbiters(.settings(record.id)) } label: { Label("Orbiter Settings…", symbol: .gearshape) }
                    .help("Orbiter Settings…")
                    .disabled(operationBusy)
                    .accessibilityIdentifier("orbie-panel-bot-settings")
            }
            Button { openTerminal() } label: { Label(openTabTitle, symbol: .terminal) }
                .help(canOpenTerminal ? openTabTitle : "The terminal is unavailable. Use the recovery controls below.")
                .disabled(!canOpenTerminal).accessibilityIdentifier("orbie-panel-terminal")
            actionsButton
        }
        .labelStyle(.iconOnly)
        .buttonStyle(.borderless)
        .padding(.leading, sidebarVisible ? 20 : 76)
        .padding(.trailing, 20)
        .padding(.vertical, 12)
        .background {
            FloatingPanelDragArea(allowsDoubleClickMaximize: true)
                .accessibilityIdentifier("orbie-panel-titlebar-drag")
        }
    }

    private var actionsButton: some View {
        Menu { actions } label: { Label("Conversation options", symbol: .ellipsis) }
            .menuStyle(.borderlessButton).fixedSize().labelStyle(.iconOnly)
            .macKeyboardShortcut(.orbieActions, settings: coordinator.settings.keyboardShortcuts)
            .help(coordinator.settings.keyboardShortcuts.help("Conversation options", for: .orbieActions))
            .accessibilityIdentifier("orbie-panel-actions")
    }

    private var statusCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(status.title, symbol: status.needsAttention ? .exclamationmarkTriangle : .sparkles).font(.subheadline.weight(.medium))
            if let detail = status.detail {
                Text(detail).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
            }
            HStack {
                if status == .orbiterDisabled, let record {
                    Button("Orbiter Settings…") { showOrbiters(.settings(record.id)) }
                        .disabled(operationBusy)
                        .accessibilityIdentifier("orbie-panel-enable-orbiter")
                } else if canRestore {
                    AgentRoleResumeButton(tabClosed: tabClosed) {
                        let id = selectedID
                        perform {
                            if let id {
                                try await coordinator.orbiters?.restoreOriginalConversation(id)
                            } else {
                                await coordinator.orbie?.restoreOriginalConversation()
                            }
                            refreshRevision += 1
                        }
                    }.disabled(operationBusy)
                } else if status == .setup || status == .disabled {
                    Button(status == .disabled ? "Enable Orbie" : "Set Up Orbie…") {
                        if status == .disabled {
                            perform {
                                await coordinator.orbie?.setEnabled(true)
                                refreshRevision += 1
                            }
                        } else {
                            prepareCreation()
                        }
                    }.disabled(operationBusy).accessibilityIdentifier("orbie-panel-setup")
                } else if canOpenTerminal {
                    Button(openTabTitle) { openTerminal() }.accessibilityIdentifier("orbie-panel-open-agent")
                }
                if status.needsAttention {
                    Button(startupIssue == nil ? "Recheck" : "Retry Startup") { Task { await recheck() } }
                        .disabled(operationBusy).accessibilityIdentifier("orbie-panel-recheck")
                }
            }.controlSize(.small)
        }.padding(12).frame(maxWidth: .infinity, alignment: .leading)
            .background(status.needsAttention ? Color.orange.opacity(0.07) : Color.secondary.opacity(0.05), in: RoundedRectangle(cornerRadius: 8))
    }

    private var switcher: some View {
        VStack(alignment: .leading, spacing: 8) {
            if hostItems.count > 1 {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Hosts")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                    ForEach(hostItems) { host in
                        let isSelected = host.id == selectedHostID
                        Button { selectHost(host.id) } label: {
                            HStack(spacing: 7) {
                                Circle().fill(host.statusColor).frame(width: 7, height: 7)
                                Text(host.title).font(.caption.weight(isSelected ? .semibold : .regular)).lineLimit(1)
                                Spacer()
                                if isSelected {
                                    Symbols.checkmark.image.font(.caption2.weight(.semibold)).foregroundStyle(OrbieChatStyle.accent)
                                }
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 5)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(isSelected ? OrbieChatStyle.accent.opacity(0.12) : .clear, in: RoundedRectangle(cornerRadius: 6))
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("orbie-panel-host-\(host.id)")
                    }
                }
                Divider()
            }
            TextField("Find a conversation or project", text: $query).textFieldStyle(.roundedBorder).accessibilityIdentifier("orbie-panel-search")
            ScrollView {
                VStack(alignment: .leading, spacing: 4) {
                    if query.isEmpty || "Orbie".localizedStandardContains(query) {
                        agentChoice(id: nil, title: "Orbie", subtitle: nil, icon: nil)
                    }
                    if let service = coordinator.orbiters {
                        let entries = OrbieAgentCatalog.search(OrbieAgentCatalog.summaries(agents: service.contacts, messages: service.messages, instances: service.instances), query: query, limit: service.contacts.count)
                        ForEach(entries) { entry in
                            let bot = service.record(forChatID: entry.id)?.bot
                            agentChoice(
                                id: entry.id,
                                title: entry.title,
                                subtitle: entry.project,
                                icon: bot?.icon,
                                isDisabled: bot?.effectiveState == .disabled
                            )
                        }
                        if entries.isEmpty {
                            Text("No matching Orbiters").font(.caption).foregroundStyle(.secondary).padding(8)
                        }
                    }
                }
            }.frame(maxHeight: 250)
            Divider()
            Button("Create Orbiter…") { showOrbiters(.create) }
                .disabled(coordinator.orbie?.record?.enabled != true)
            Button("Manage Orbiters…") { showOrbiters() }
                .disabled(coordinator.orbie?.record == nil)
        }.padding(12).frame(width: 320)
    }

    private func agentChoice(id: String?, title: String, subtitle: String?, icon: String?, isDisabled: Bool = false) -> some View {
        let resolved = id == nil ? (icon: nil as String?, displayTitle: title) : OrbieChatIdentity.splitTitle(title, explicitIcon: icon)
        return Button { selectAgent(id) } label: {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Group {
                        if let glyph = resolved.icon {
                            Text(glyph).font(.subheadline).opacity(isDisabled ? 0.55 : 1)
                        } else {
                            (id == nil ? Symbols.sparkles : Symbols.arrowTriangleBranch).image
                                .foregroundStyle(isDisabled ? AnyShapeStyle(.secondary) : AnyShapeStyle(OrbieChatStyle.accent))
                        }
                    }
                    .frame(width: 16)
                    Text(resolved.displayTitle)
                        .foregroundStyle(isDisabled ? .secondary : .primary)
                        .lineLimit(1)
                    if isDisabled {
                        Text("Disabled")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(.secondary.opacity(0.14), in: Capsule())
                    }
                    Spacer()
                    if selectedID == id {
                        Symbols.checkmark.image
                    }
                }
                if let subtitle {
                    Text(subtitle).font(.caption2).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                }
            }
        }.buttonStyle(.plain).padding(8).frame(maxWidth: .infinity, alignment: .leading)
            .background(selectedID == id ? Color.accentColor.opacity(0.1) : .clear, in: RoundedRectangle(cornerRadius: 6))
            .accessibilityIdentifier("orbie-panel-agent-\(id ?? "orbie")")
    }

    @ViewBuilder
    private var actions: some View {
        if let record, record.bot != nil {
            Button("Orbiter Settings…") { showOrbiters(.settings(record.id)) }.disabled(operationBusy)
            Divider()
        }
        Button("Original Replies") { originalRequestID = UUID() }
        Button(openTabTitle, action: openTerminal).disabled(!canOpenTerminal)
        Divider()
        Button("Create Orbiter…") { showOrbiters(.create) }
            .disabled(coordinator.orbie?.record?.enabled != true)
        Button("Manage Orbiters…") { showOrbiters() }
            .disabled(coordinator.orbie?.record == nil)
        Divider()
        Button("Refresh") { Task { await recheck() } }.disabled(operationBusy)
        if selectedID == nil, let orbie = coordinator.orbie {
            Toggle("Enabled on this Mac", isOn: Binding(get: { orbie.record?.enabled == true }, set: { value in
                perform {
                    await orbie.setEnabled(value)
                    refreshRevision += 1
                }
            }))
            .disabled(operationBusy)
            if orbie.record?.creation != nil {
                Button("Set Up Again…") { confirmsRebuild = true }.disabled(operationBusy)
            }
            if orbie.record?.pendingMessageID != nil {
                Button("Keep Draft and Clear Unstarted Request") {
                    perform {
                        await orbie.reviewUnstartedRequest()
                        refreshRevision += 1
                    }
                }.disabled(operationBusy)
            }
        }
        if coordinator.orbieSessionPlacementIssue != nil {
            Button("Retry Grouping") { Task { await coordinator.refreshOrbieSessionPlacement() } }.disabled(operationBusy)
        }
        Divider()
        Button("Close") { coordinator.orbiePanel.dismiss(restoreFocus: true) }.keyboardShortcut(.cancelAction)
    }

    private func handleRoleAction(_ id: UUID, _ action: String, _ state: OrbieChatSnapshot) {
        switch action {
        case "save-bot",
             "preview-bot":
            showOrbiters(.reply(state.conversationID, id))
        case "dismiss-bot":
            perform {
                _ = try await endpoint.request(.dismissOrbiterSuggestion(messageID: id), hostID: state.hostID)
                refreshRevision += 1
            }
        case "give":
            perform {
                let response = try await endpoint.request(.report(conversationID: state.conversationID, messageID: id), hostID: state.hostID)
                guard let report = response.report else { throw AgentWorkflowError("This Orbiter has no verified reply to share.") }
                try coordinator.stageLocalOrbieReport(report)
                selectAgent(nil)
            }
        case "attachments":
            perform {
                try await MacOrbieFilePresenter.revealAttachments(endpoint: endpoint, conversationID: state.conversationID, hostID: state.hostID, messageID: id)
            }
        default:
            if let target = OrbieChatEndpoint.delegatedAgent(action, hostID: state.hostID) {
                coordinator.orbiePanel.dismiss(restoreFocus: false)
                coordinator.revealAgentTab(target, pairID: nil)
            } else if action.hasPrefix("orbiter:") {
                selectAgent(String(action.dropFirst("orbiter:".count)))
            } else if action.hasPrefix("workflow-run:"), let runID = UUID(uuidString: String(action.dropFirst("workflow-run:".count))) {
                coordinator.orbiePanel.dismiss(restoreFocus: false)
                coordinator.openMainWorkflows(
                    path: [.host("local"), .run(route: "local", hostID: state.hostID, id: runID)],
                    source: .userSelection,
                    openWindow: openWindow
                )
            } else if action.hasPrefix("workflow:"), let workflowID = UUID(uuidString: String(action.dropFirst("workflow:".count))) {
                perform {
                    try await coordinator.openOrbieWorkflow(workflowID, openWindow: openWindow)
                }
            }
        }
    }

    private func recordInterruptedAttachment(_ message: String) {
        interruptedAttachmentNotice = message
        interruptedAttachmentNavigationID = coordinator.orbiePanel.navigationID
    }

    private func clearInterruptedAttachmentNotice() {
        interruptedAttachmentNotice = nil
        interruptedAttachmentNavigationID = nil
    }

    private func selectHost(_ hostID: String) {
        guard hostID != coordinator.orbiePanel.selectedHostID else { return }
        showsSwitcher = false
        query = ""
        notice = nil
        clearInterruptedAttachmentNotice()
        coordinator.orbiePanel.showHost(hostID, preserveConversationIfSameHost: false)
    }

    private func selectAgent(_ id: String?) {
        selectedID = id.flatMap { coordinator.orbiters?.record(forChatID: $0)?.id ?? $0 }
        query = ""
        notice = nil
        clearInterruptedAttachmentNotice()
        showsSwitcher = false
    }

    private func recheck() async {
        guard !retryingStartup else { return }
        if startupIssue != nil {
            retryingStartup = true
            await coordinator.retryOrbieStartup()
            retryingStartup = false
            await coordinator.configureLocalOrbieDrafts()
        }
        if selectedID == nil {
            await coordinator.orbie?.refresh(inspect: true)
            await coordinator.orbiters?.refresh(inspect: false)
        } else {
            await coordinator.orbiters?.refresh(inspect: true)
            await coordinator.orbie?.refresh(inspect: false)
        }
        refreshRevision += 1
    }

    private func openTerminal() {
        let id = selectedID
        perform {
            if let id {
                try await coordinator.openOrbiter(id, openWindow: openWindow)
            } else {
                try await coordinator.openOrbieTerminal(openWindow: openWindow)
            }
        }
    }

    private func prepareCreation() {
        guard let orbie = coordinator.orbie, let record = orbie.record else { return }
        perform {
            let options = try await coordinator.workflowAgentCreation(hostID: record.hostID)
            let engines = options.agents.filter { OrbieChatWire.engineIDs.contains($0.id) }
            creation = NewAgentTabConfiguration(
                id: .init(hostID: "local", sessionName: "Orbie"), initialDirectory: orbie.directory,
                agents: engines, directorySource: options.directorySource,
                unavailableReason: engines.isEmpty ? "No supported engines are available. Check Settings → Agents." : nil,
                allowsDirectorySelection: false
            ) { request in
                guard let pluginID = request.pluginID else { throw AgentWorkflowError("Choose an engine for Orbie.") }
                try await orbie.create(pluginID: pluginID, providerID: request.providerID)
                creation = nil
                refreshRevision += 1
            }
        }
    }

    private func showOrbiters(_ page: OrbiterManagerRoute.Page = .directory) {
        showsSwitcher = false
        orbitersSheet = .init(page)
    }

    private func dismissOrCloseMenu() {
        if showsSwitcher {
            showsSwitcher = false
        } else {
            coordinator.orbiePanel.dismiss(restoreFocus: true)
        }
    }

    private func perform(_ operation: @escaping @MainActor () async throws -> Void) {
        notice = nil
        Task { do { try await operation() } catch { notice = error.localizedDescription } }
    }
}
