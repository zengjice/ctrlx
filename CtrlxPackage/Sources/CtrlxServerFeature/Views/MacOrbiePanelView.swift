import AppKit
import CtrlxCommon
import CtrlxNetworking
import CtrlxPluginProtocol
import SwiftUI

@MainActor
public struct MacOrbiePanelView: View {
    @Environment(AppCoordinator.self) private var coordinator
    @Environment(\.openWindow) private var openWindow
    private var selectedID: String? {
        get { coordinator.orbiePanel.selectedAgentID }
        nonmutating set { coordinator.orbiePanel.selectedAgentID = newValue }
    }

    @State private var query = ""
    @State private var notice: String?
    @State private var originalRequestID: UUID?
    @State private var refreshRevision = 0
    @State private var showsSwitcher = false
    @State private var stopMessage: AgentMessage?
    @State private var orbitersSheet: OrbiterManagerRoute?
    @State private var retryingStartup = false
    @State private var showsSidebar = true
    @State private var creation: NewAgentTabConfiguration?
    @State private var confirmsRebuild = false
    @State private var latestSnapshot: OrbieChatSnapshot?
    @State private var filePresenter = MacOrbieFilePresenter()

    public init() { }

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
        [.init(id: "orbie", title: "Orbie")] + (coordinator.orbiters?.contacts ?? []).map {
            .init(
                id: $0.id,
                title: $0.title,
                detail: $0.bot?.kind == .vocabulary ? "Built-in · Vocabulary" : $0.directory,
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

    private var olderCursor: UUID? {
        if latestSnapshot?.historySource == .native {
            return latestSnapshot?.chat?.olderPageBeforeID
        }
        return latestSnapshot?.olderPageEndID
    }

    private var canPaginateLatest: Bool {
        guard let latestSnapshot, latestSnapshot.conversationID == conversationID else { return false }
        return coordinator.orbiePanel.pagination.canPaginate(snapshotSource: latestSnapshot.historySource ?? .saved, conversationID: conversationID)
    }

    public var body: some View {
        GeometryReader { geometry in
            HStack(spacing: 0) {
                if showsSidebar, geometry.size.width >= 840 {
                    OrbieChatSidebar(items: conversations, selection: selectedID ?? "orbie", select: { selectAgent($0 == "orbie" ? nil : $0) }, create: { showOrbiters(.create) }, manage: { showOrbiters() })
                }
                VStack(spacing: 0) {
                    header(sidebarAvailable: geometry.size.width >= 840)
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
                                    coordinator.orbiePanel.resolveSelectedAgentID(canonical)
                                }
                            },
                            onLatestPageLoaded: { requestID in
                                coordinator.orbiePanel.completeLatestHistoryRequest(requestID)
                            },
                            onRoleAction: handleRoleAction,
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
                        Spacer(minLength: 0)
                        statusAndNotices
                    }
                }
            }
        }
        .frame(minWidth: 520, minHeight: 480)
        .tint(OrbieChatStyle.accent)
        .background(.background)
        .background(OrbiePanelWindowAttachment(controller: coordinator.orbiePanel))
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
            stopMessage = nil
        }
        .onChange(of: coordinator.orbiePanel.isVisible) { _, visible in
            if !visible {
                showsSwitcher = false
            }
        }
        .onChange(of: [selectedID, record?.id], initial: true) {
            if let id = record?.id, id != selectedID {
                coordinator.orbiePanel.resolveSelectedAgentID(id)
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
                    draftHost: "local"
                ) { id in
                    selectAgent(id == OrbieChatWire.mainConversation ? nil : id)
                    refreshRevision += 1
                }
            }
        }
        .confirmationDialog("Stop waiting for this reply?", isPresented: Binding(get: { stopMessage != nil }, set: {
            if !$0 {
                stopMessage = nil
            }
        })) {
            if let message = stopMessage {
                Button("Stop Waiting", role: .destructive) {
                    let isOrbie = selectedID == nil
                    perform {
                        if isOrbie {
                            await coordinator.orbie?.endMessage(message)
                        } else {
                            try await coordinator.orbiters?.stopWaiting(message)
                        }
                        refreshRevision += 1
                    }
                    stopMessage = nil
                }
            }
        } message: { Text("Work already in progress can continue and sent messages stay in the conversation. Wait for the terminal to become idle before sending again.") }
    }

    @ViewBuilder
    private var statusAndNotices: some View {
        if status != .ready, status != .working, status != .confirming, status != .verifying {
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

    private func header(sidebarAvailable: Bool) -> some View {
        HStack(spacing: 12) {
            if sidebarAvailable {
                Button { showsSidebar.toggle() } label: { Label("Toggle conversations", symbol: .sidebarLeft) }
                    .labelStyle(.iconOnly).buttonStyle(.borderless)
            }
            Button {
                showsSwitcher.toggle()
            } label: {
                HStack(spacing: 6) {
                    OrbieChatIdentity(title: title, subtitle: status.title, isOrbiter: selectedID != nil)
                    Symbols.chevronDown.image.font(.caption2).foregroundStyle(.secondary)
                }
            }.buttonStyle(.plain).help("Switch Orbie or Orbiter").accessibilityIdentifier("orbie-panel-switcher")
                .popover(isPresented: $showsSwitcher, arrowEdge: .bottom) { switcher }
            Spacer(minLength: 0)
            Button { openTerminal() } label: { Label(openTabTitle, symbol: .terminal) }
                .help(canOpenTerminal ? openTabTitle : "The terminal is unavailable. Use the recovery controls below.")
                .disabled(!canOpenTerminal).accessibilityIdentifier("orbie-panel-terminal")
            actionsButton
        }.labelStyle(.iconOnly).buttonStyle(.borderless).padding(.horizontal, 20).padding(.vertical, 12)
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
                if canRestore {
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
            TextField("Find a conversation or project", text: $query).textFieldStyle(.roundedBorder).accessibilityIdentifier("orbie-panel-search")
            ScrollView {
                VStack(alignment: .leading, spacing: 4) {
                    if query.isEmpty || "Orbie".localizedStandardContains(query) {
                        agentChoice(id: nil, title: "Orbie", subtitle: nil)
                    }
                    if let service = coordinator.orbiters {
                        let entries = OrbieAgentCatalog.search(OrbieAgentCatalog.summaries(agents: service.contacts, messages: service.messages, instances: service.instances), query: query, limit: service.contacts.count)
                        ForEach(entries) { entry in
                            agentChoice(
                                id: entry.id,
                                title: entry.title,
                                subtitle: entry.project,
                                isDisabled: service.record(forChatID: entry.id)?.bot?.effectiveState == .disabled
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
            Button("Manage Orbiters…") { showOrbiters() }
        }.padding(12).frame(width: 320)
    }

    private func agentChoice(id: String?, title: String, subtitle: String?, isDisabled: Bool = false) -> some View {
        Button { selectAgent(id) } label: {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Label(title, symbol: id == nil ? .sparkles : .arrowTriangleBranch)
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
        Button("Original Replies") { originalRequestID = UUID() }
        Button(openTabTitle, action: openTerminal).disabled(!canOpenTerminal)
        Button("Manage Orbiters…") { showOrbiters() }
        Divider()
        Button("Create Orbiter…") { showOrbiters(.create) }
        Divider()
        if let older = olderCursor {
            Button("Earlier Messages") {
                guard canPaginateLatest else { return }
                coordinator.orbiePanel.pagination.loadEarlier(cursor: older)
            }.disabled(!canPaginateLatest || operationBusy)
        }
        if coordinator.orbiePanel.pagination.canGoNewer || coordinator.orbiePanel.pagination.isViewingEarlier {
            Button("Newer Messages") {
                guard canPaginateLatest else { return }
                coordinator.orbiePanel.pagination.loadNewer(
                    savedNewerCursor: latestSnapshot?.newerPageStartID,
                    isLegacyV1: latestSnapshot?.sharedChatVersion != AgentChatWire.version,
                    scrollToBottomOnLatest: true
                )
            }.disabled(!canPaginateLatest || operationBusy)
        }
        Button("Latest Messages") {
            coordinator.orbiePanel.pagination.returnToLatest(scrollToBottom: true)
            refreshRevision += 1
        }.disabled(operationBusy)
        Divider()
        Button("Refresh") { Task { await recheck() } }.disabled(operationBusy)
        if let pending {
            Button("Stop Waiting…") { stopMessage = pending }.disabled(operationBusy)
        }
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
                coordinator.revealAgentTab(target, pairID: nil)
            } else if action.hasPrefix("orbiter:") {
                selectAgent(String(action.dropFirst("orbiter:".count)))
            } else if action.hasPrefix("workflow-run:"), let runID = UUID(uuidString: String(action.dropFirst("workflow-run:".count))) {
                coordinator.workflowNavigation.path = [.host("local"), .run(route: "local", hostID: state.hostID, id: runID)]
                openWindow(id: "workflows")
            } else if action.hasPrefix("workflow:"), let workflowID = UUID(uuidString: String(action.dropFirst("workflow:".count))) {
                perform {
                    try await coordinator.openOrbieWorkflow(workflowID, openWindow: openWindow)
                }
            }
        }
    }

    private func selectAgent(_ id: String?) {
        selectedID = id.flatMap { coordinator.orbiters?.record(forChatID: $0)?.id ?? $0 }
        query = ""
        notice = nil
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
