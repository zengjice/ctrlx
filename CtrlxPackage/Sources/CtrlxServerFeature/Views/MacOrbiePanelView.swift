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
    @State private var latestRequestID: UUID?
    @State private var loadingHistoryRequestID: UUID?
    @State private var showsSwitcher = false
    @State private var showsModelPicker = false
    private var switchingModel: Bool {
        coordinator.agentModelSwitches.isSwitching(hostID: nil, instance: instance)
    }

    @State private var stopMessage: AgentMessage?
    @State private var orbitersSheet: OrbiterManagerRoute?
    @State private var sending = false
    @State private var retryingStartup = false
    @State private var mountsConversation = true
    @State private var showsSidebar = true
    @State private var creation: NewAgentTabConfiguration?
    @State private var confirmsRebuild = false

    public init() { }

    private var record: OrbiterRecord? {
        selectedID.flatMap { coordinator.orbiters?.record(forChatID: $0) }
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

    private var messages: [AgentMessage] {
        if selectedID == nil {
            return coordinator.orbie?.historyPage.messages ?? []
        }
        guard let record else { return [] }
        return coordinator.orbiters?.history(record) ?? []
    }

    private var page: AgentMessagePage {
        if selectedID == nil {
            return coordinator.orbie?.historyPage ?? .init()
        }
        guard coordinator.orbiters?.historyAgentID == record?.id else { return .init() }
        return coordinator.orbiters?.historyPage ?? .init()
    }

    private var conversations: [OrbieChatSidebar.Item] {
        [.init(id: "orbie", title: "Orbie")] + (coordinator.orbiters?.contacts ?? []).map {
            .init(id: $0.id, title: $0.title, detail: $0.bot?.kind == .vocabulary ? "Built-in · Vocabulary" : $0.directory)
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
        guard let record, let service = coordinator.orbiters else { return .unavailable("Choose another conversation or open Orbiters to find the saved conversation.") }
        return service.panelStatus(record)
    }

    private var operationBusy: Bool {
        sending || switchingModel || retryingStartup || (selectedID == nil ? coordinator.orbie?.isBusy ?? (startupIssue == nil) : coordinator.orbiters?.isBusy ?? (startupIssue == nil))
    }

    private var availability: String? {
        if selectedID == nil {
            return coordinator.orbie?.availability ?? (coordinator.orbie == nil ? "Loading…" : nil)
        }
        guard let record, let service = coordinator.orbiters else { return "Orbiter unavailable" }
        return service.availability(record)
    }

    private var draft: Binding<String> {
        let id = selectedID
        return Binding(get: {
            if let id {
                return coordinator.orbiters?.drafts[id] ?? ""
            }
            return coordinator.orbie?.draft ?? ""
        }, set: { value in
            if let id {
                coordinator.orbiters?.drafts[id] = value
            } else {
                coordinator.orbie?.draft = value
            }
        })
    }

    private var canSend: Bool {
        !operationBusy && availability == nil && !draft.wrappedValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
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

    private var showsConversation: Bool {
        !messages.isEmpty || status != .ready || notice != nil || serviceIssue != nil
    }

    public var body: some View {
        GeometryReader { geometry in
            HStack(spacing: 0) {
                if showsSidebar, geometry.size.width >= 840 {
                    OrbieChatSidebar(items: conversations, selection: selectedID ?? "orbie", select: { selectAgent($0 == "orbie" ? nil : $0) }, create: { showOrbiters(.create) }, manage: { showOrbiters() })
                }
                VStack(spacing: 0) {
                    header(sidebarAvailable: geometry.size.width >= 840)
                    historyControls
                    if showsConversation {
                        if mountsConversation, !messages.isEmpty {
                            OrbieConversationView(messages: messages, title: title, orbiterID: selectedID, onStop: { stopMessage = $0 }, onGiveToOrbie: giveToOrbie, onSelectOrbiter: { selectAgent($0) }, onSaveBot: { showOrbiters(.reply(selectedID ?? "orbie", $0)) }, originalRequestID: originalRequestID, latestRequestID: latestRequestID, isLatestPage: page.newerPageEndID == nil)
                                .id(selectedID ?? "orbie")
                                .accessibilityIdentifier("orbie-panel-conversation")
                                .frame(maxHeight: .infinity)
                        } else {
                            Spacer(minLength: 0)
                        }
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
                    } else if let bot = record?.bot {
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
                    composer
                }
            }
        }
        .frame(minWidth: 520, minHeight: 480)
        .tint(OrbieChatStyle.accent)
        .background(.background)
        .background(OrbiePanelWindowAttachment(controller: coordinator.orbiePanel))
        .onExitCommand { dismissOrCloseMenu() }
        .onDisappear { Task { await saveDrafts() } }
        .onChange(of: coordinator.orbiePanel.navigationID) {
            notice = nil
            showsSwitcher = false
            showsModelPicker = false
            orbitersSheet = nil
            stopMessage = nil
        }
        .onChange(of: coordinator.orbiePanel.isVisible) { _, visible in
            mountsConversation = visible
            if !visible {
                showsSwitcher = false
                showsModelPicker = false
                Task { await saveDrafts() }
            }
        }
        .onChange(of: instance?.id) { showsModelPicker = false }
        .onChange(of: [selectedID, record?.id], initial: true) {
            if let id = record?.id, id != selectedID {
                coordinator.orbiePanel.resolveSelectedAgentID(id)
            }
        }
        .task(id: [selectedID, record?.id]) {
            coordinator.orbiters?.historyAgentID = record?.id
            await refresh(inspect: false)
            await applyLatestHistoryRequest()
        }
        .task(id: coordinator.orbiePanel.navigationID) {
            await applyLatestHistoryRequest()
        }
        .onChange(of: operationBusy) { _, busy in
            if !busy, (selectedID == nil ? coordinator.orbie?.issue : coordinator.orbiters?.issue) == nil {
                Task { await applyLatestHistoryRequest() }
            }
        }
        .onChange(of: coordinator.showsOrbitersRequested, initial: true) { _, requested in
            if requested {
                showOrbiters()
                coordinator.showsOrbitersRequested = false
            }
        }
        .task(id: coordinator.orbiePanel.isVisible) {
            guard coordinator.orbiePanel.isVisible else { return }
            while !Task.isCancelled {
                await refresh()
                await applyLatestHistoryRequest()
                do { try await Task.sleep(for: .seconds(3)) } catch { return }
            }
        }
        .task(id: draft.wrappedValue) {
            do { try await Task.sleep(for: .milliseconds(300))
                try Task.checkCancellation()
            } catch { return }
            await saveDrafts()
        }
        .sheet(item: $creation) {
            NewAgentTabPanel(configuration: $0, destinationDescription: "Choose the engine and Provider for Orbie.", title: "Create Orbie")
        }
        .confirmationDialog("Detach the old Orbie binding?", isPresented: $confirmsRebuild) {
            Button("Set Up Orbie Again") { Task { await coordinator.orbie?.resetBinding() } }
        } message: { Text("Orbie’s existing tab, messages and files will be kept. You can create a new Orbie afterward.") }
        .sheet(item: $orbitersSheet) { route in
            if let hostID = coordinator.orbie?.record?.hostID {
                OrbiterBotManager(route: route, hostID: hostID, endpoint: coordinator.localBotEndpoint) { id in
                    selectAgent(id == OrbieChatWire.mainConversation ? nil : id)
                }
            }
        }
        .confirmationDialog("Stop waiting for this reply?", isPresented: Binding(get: { stopMessage != nil }, set: {
            if !$0 {
                stopMessage = nil
            }
        })) {
            if let message = stopMessage {
                Button("Stop Waiting") {
                    let isOrbie = selectedID == nil
                    perform {
                        if isOrbie {
                            await coordinator.orbie?.endMessage(message)
                        } else {
                            try await coordinator.orbiters?.stopWaiting(message)
                        }
                    }
                    stopMessage = nil
                }
            }
        } message: { Text("Work already in progress can continue and sent messages stay in the conversation. Wait for the terminal to become idle before sending again.") }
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

    @ViewBuilder
    private var historyControls: some View {
        if page.olderPageEndID != nil || page.newerPageEndID != nil {
            HStack(spacing: 16) {
                if let older = page.olderPageEndID {
                    Button("Earlier Messages") { Task { await loadHistory(endingAt: older) } }.accessibilityIdentifier("orbie-chat-earlier")
                }
                if let newer = page.newerPageEndID {
                    Button("Newer Messages") { Task { await loadHistory(endingAt: newer) } }.accessibilityIdentifier("orbie-chat-newer")
                }
                Spacer()
                if page.newerPageEndID != nil {
                    Button("Back to Latest Messages") { Task { await loadHistory(endingAt: nil) } }.accessibilityIdentifier("orbie-chat-latest")
                }
            }.font(.caption).buttonStyle(.borderless).disabled(operationBusy)
                .padding(.horizontal, 20).padding(.vertical, 6)
        }
    }

    private var composer: some View {
        VStack(spacing: 6) {
            HStack(alignment: .bottom, spacing: 10) {
                OrbiePanelComposer(text: draft, focusID: coordinator.orbiePanel.isVisible && !showsSwitcher && !showsModelPicker && orbitersSheet == nil ? selectedID ?? "orbie" : nil, send: send, dismiss: dismissOrCloseMenu)
                    .id(selectedID ?? "orbie")
                    .overlay(alignment: .topLeading) {
                        if draft.wrappedValue.isEmpty {
                            Text("Message \(title)…")
                                .foregroundStyle(.tertiary).padding(.top, 4).allowsHitTesting(false).accessibilityHidden(true)
                        }
                    }
                    .frame(minHeight: OrbieSendButton.minimumHitSize)
                OrbieSendButton(enabled: canSend, send: send)
                    .help("Send (Return)").accessibilityIdentifier("orbie-panel-send")
            }
            HStack {
                if let instance, coordinator.pluginRegistry?.core(instance.pluginID) is any AgentModelProviding {
                    AgentModelStatusBar(
                        hostID: nil, paneID: instance.paneID, isVisible: coordinator.orbiePanel.isVisible || showsModelPicker,
                        compactPicker: $showsModelPicker, expectedInstance: instance
                    )
                    .environment(coordinator.windowManager)
                    .environment(coordinator.settings)
                    .id(instance.id)
                    .disabled(operationBusy && !showsModelPicker)
                } else {
                    Text("This Mac").font(.caption2).foregroundStyle(.secondary)
                }
                Spacer()
                Text(availability == nil ? "⇧ Return for a new line" : "Draft kept · Send manually when ready")
                    .font(.caption2).foregroundStyle(.secondary)
            }
        }.orbieComposerSurface().frame(maxWidth: 824)
            .padding(.horizontal, 20).padding(.top, 8).padding(.bottom, 16).fixedSize(horizontal: false, vertical: true)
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
                        }
                    }.disabled(operationBusy)
                } else if status == .setup || status == .disabled {
                    Button(status == .disabled ? "Enable Orbie" : "Set Up Orbie…") {
                        if status == .disabled {
                            Task { await coordinator.orbie?.setEnabled(true) }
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
                        ForEach(entries) { entry in agentChoice(id: entry.id, title: entry.title, subtitle: entry.project) }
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

    private func agentChoice(id: String?, title: String, subtitle: String?) -> some View {
        Button { selectAgent(id) } label: {
            VStack(alignment: .leading, spacing: 3) {
                HStack {
                    Label(title, symbol: id == nil ? .sparkles : .arrowTriangleBranch).lineLimit(1)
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
        if let older = page.olderPageEndID {
            Button("Earlier Messages") { Task { await loadHistory(endingAt: older) } }.disabled(operationBusy)
        }
        if let newer = page.newerPageEndID {
            Button("Newer Messages") { Task { await loadHistory(endingAt: newer) } }.disabled(operationBusy)
        }
        Button("Latest Messages") { Task { await loadHistory(endingAt: nil) } }.disabled(operationBusy)
        Divider()
        Button("Refresh") { Task { await recheck() } }.disabled(operationBusy)
        if let pending {
            Button("Stop Waiting…") { stopMessage = pending }.disabled(operationBusy)
        }
        if selectedID == nil, let orbie = coordinator.orbie {
            Toggle("Enabled on this Mac", isOn: Binding(get: { orbie.record?.enabled == true }, set: { value in Task { await orbie.setEnabled(value) } }))
                .disabled(operationBusy)
            if orbie.record?.creation != nil {
                Button("Set Up Again…") { confirmsRebuild = true }.disabled(operationBusy)
            }
            if orbie.record?.pendingMessageID != nil {
                Button("Keep Draft and Clear Unstarted Request") { Task { await orbie.reviewUnstartedRequest() } }.disabled(operationBusy)
            }
        }
        if coordinator.orbieSessionPlacementIssue != nil {
            Button("Retry Grouping") { Task { await coordinator.refreshOrbieSessionPlacement() } }.disabled(operationBusy)
        }
        Divider()
        Button("Close") { coordinator.orbiePanel.dismiss(restoreFocus: true) }.keyboardShortcut(.cancelAction)
    }

    private func selectAgent(_ id: String?) {
        selectedID = id.flatMap { coordinator.orbiters?.record(forChatID: $0)?.id ?? $0 }
        query = ""
        notice = nil
        showsSwitcher = false
    }

    private func send() {
        guard canSend else { return }
        let id = selectedID
        let viewingHistory = page.newerPageEndID != nil
        let target = instance
        let origin = coordinator.orbiePanel.takeOrigin()
        sending = true
        notice = nil
        Task {
            defer { sending = false }
            do {
                try Task.checkCancellation()
                guard !coordinator.agentModelSwitches.isSwitching(hostID: nil, instance: target) else { return }
                if let id {
                    try await coordinator.orbiters?.send(id)
                } else {
                    await coordinator.orbie?.send(origin: origin)
                }
                if selectedID == id {
                    if viewingHistory {
                        await loadHistory(endingAt: nil)
                    } else {
                        latestRequestID = UUID()
                    }
                }
            } catch { notice = error.localizedDescription }
        }
    }

    private func refresh(inspect: Bool = true) async {
        if selectedID == nil {
            await coordinator.orbie?.refresh(inspect: inspect)
            await coordinator.orbiters?.refresh(inspect: false)
        } else {
            await coordinator.orbiters?.refresh(inspect: inspect)
            await coordinator.orbie?.refresh(inspect: false)
        }
    }

    private func recheck() async {
        guard !retryingStartup else { return }
        if startupIssue != nil {
            retryingStartup = true
            await coordinator.retryOrbieStartup()
            retryingStartup = false
        }
        await refresh()
    }

    private func saveDrafts() async {
        await coordinator.orbie?.saveDraft()
        await coordinator.orbiters?.saveDrafts()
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

    private func loadHistory(endingAt id: UUID?) async {
        let selection = selectedID
        let loaded: Bool
        if selectedID == nil {
            loaded = await coordinator.orbie?.loadHistory(endingAt: id) ?? false
        } else if let record, coordinator.orbiters?.historyAgentID == record.id {
            loaded = await coordinator.orbiters?.loadHistory(endingAt: id, forAgentID: record.id) ?? false
        } else {
            loaded = false
        }
        if loaded, selectedID == selection, !Task.isCancelled {
            latestRequestID = UUID()
        }
    }

    private func applyLatestHistoryRequest() async {
        let panel = coordinator.orbiePanel
        guard let requestID = panel.latestHistoryRequestID, loadingHistoryRequestID != requestID else { return }
        let selection = record?.id ?? selectedID
        loadingHistoryRequestID = requestID
        defer {
            if loadingHistoryRequestID == requestID {
                loadingHistoryRequestID = nil
            }
        }
        let loaded: Bool
        if selection == nil {
            loaded = await coordinator.orbie?.loadHistory(endingAt: nil) ?? false
        } else if let record, let service = coordinator.orbiters {
            service.historyAgentID = record.id
            loaded = await service.loadHistory(endingAt: nil, forAgentID: record.id)
        } else {
            return
        }
        guard
            loaded, !Task.isCancelled, panel.latestHistoryRequestID == requestID,
            panel.navigationID == requestID, (record?.id ?? selectedID) == selection else { return }
        panel.completeLatestHistoryRequest(requestID)
        latestRequestID = UUID()
    }

    private var giveToOrbie: ((AgentMessage) -> Void)? {
        guard let record else { return nil }
        return { message in
            perform {
                guard let orbie = coordinator.orbie else { throw AgentWorkflowError("Orbie is unavailable.") }
                try await orbie.stageReport(OrbieAgentCatalog.reportDraft(title: record.title, message: message, botID: record.bot?.conversationID))
                selectAgent(nil)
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
            }
        }
    }

    private func showOrbiters(_ page: OrbiterManagerRoute.Page = .directory) {
        showsSwitcher = false
        orbitersSheet = .init(page)
    }

    private func dismissOrCloseMenu() {
        if showsSwitcher || showsModelPicker {
            showsSwitcher = false
            showsModelPicker = false
        } else {
            coordinator.orbiePanel.dismiss(restoreFocus: true)
        }
    }

    private func perform(_ operation: @escaping @MainActor () async throws -> Void) {
        notice = nil
        Task { do { try await operation() } catch { notice = error.localizedDescription } }
    }
}
