#if os(macOS)
    import CtrlxCommon
    import CtrlxNetworking
    import SwiftUI

    @MainActor
    public struct MacOrbieView: View {
        @Environment(AppCoordinator.self) private var coordinator
        @Environment(\.openWindow) private var openWindow
        @State private var creation: NewAgentTabConfiguration?
        @State private var error: String?
        @State private var confirmsRebuild = false
        @State private var showsTasks = false
        @State private var originalRequestID: UUID?
        @State private var selectedID: String?
        @State private var showsSidebar = true
        @State private var showsModelPicker = false
        private var switchingModel: Bool {
            coordinator.agentModelSwitches.isSwitching(hostID: nil, instance: coordinator.orbie?.instance)
        }

        public init() { }

        public var body: some View {
            Group {
                if let orbie = coordinator.orbie {
                    GeometryReader { geometry in
                        HStack(spacing: 0) {
                            if showsSidebar, geometry.size.width >= 840 {
                                OrbieChatSidebar(items: conversations, selection: selectedID ?? "orbie", select: selectConversation, manage: { showsTasks = true })
                            }
                            if let selectedID, let service = coordinator.orbiters, let record = service.record(forChatID: selectedID) {
                                MacOrbiterChatView(service: service, record: record, conversations: conversations, select: selectConversation, manage: { showsTasks = true }, toggleSidebar: geometry.size.width >= 840 ? { showsSidebar.toggle() } : nil).id(record.id)
                            } else {
                                content(orbie, sidebarAvailable: geometry.size.width >= 840)
                            }
                        }
                    }
                    .task {
                        await orbie.refresh()
                        while !Task.isCancelled {
                            do { try await Task.sleep(for: .seconds(3)) } catch { return }
                            // While this window is open, startup and human-owned
                            // input can become ready without a manual refresh.
                            // In-flight answers only read the existing ledger.
                            await orbie.refresh(inspect: orbie.canRestore || orbie.isRestoring || (orbie.record?.creation != nil && !orbie.hasPendingMessage && orbie.availability != nil))
                        }
                    }
                } else {
                    Text(coordinator.agentWorkflowStartupError ?? "Orbie is starting on this Mac…")
                        .foregroundStyle(.secondary).padding()
                }
            }
            .frame(minWidth: 520, minHeight: 480)
            .tint(OrbieChatStyle.accent)
            .background(.background)
            .task(id: selectedID) {
                guard let selectedID, let service = coordinator.orbiters else { return }
                service.historyAgentID = selectedID
                while !Task.isCancelled {
                    await service.refresh(inspect: !service.historyPage.messages.contains(where: \.isPending))
                    do { try await Task.sleep(for: .seconds(3)) } catch { return }
                }
            }
            .onChange(of: selectedID.flatMap { coordinator.orbiters?.record(forChatID: $0)?.id }) { _, new in
                if let new, new != selectedID {
                    self.selectedID = new
                }
            }
            .sheet(item: $creation) {
                NewAgentTabPanel(configuration: $0, destinationDescription: "Choose the engine and Provider for Orbie.", title: "Create Orbie")
            }
            .sheet(isPresented: $showsTasks) {
                if let orbiters = coordinator.orbiters {
                    MacOrbitersView(service: orbiters, initialSelection: selectedID)
                }
            }
            .onChange(of: coordinator.orbiePanel.fullNavigationID, initial: true) { _, _ in
                selectConversation(coordinator.orbiePanel.fullConversationID ?? "orbie")
            }
            .onChange(of: coordinator.showsOrbitersRequested, initial: true) { _, requested in
                if requested {
                    showsTasks = true
                    coordinator.showsOrbitersRequested = false
                }
            }
            .alert("Could not open Orbie", isPresented: Binding(get: { error != nil }, set: {
                if !$0 {
                    error = nil
                }
            })) {
                Button("OK") { error = nil }
            } message: { Text(error ?? "") }
            .confirmationDialog("Detach the old Orbie binding?", isPresented: $confirmsRebuild) {
                Button("Set Up Orbie Again") { Task { await coordinator.orbie?.resetBinding() } }
            } message: { Text("Orbie’s existing tab, messages and files will be kept. You can create a new Orbie afterward.") }
        }

        private var conversations: [OrbieChatSidebar.Item] {
            [.init(id: "orbie", title: "Orbie")] + (coordinator.orbiters?.agents ?? []).map {
                .init(id: $0.id, title: $0.title, detail: $0.creation?.vocabularyTask != nil ? "Built-in · Vocabulary" : $0.directory)
            }
        }

        private func selectConversation(_ id: String) {
            selectedID = id == "orbie" ? nil : coordinator.orbiters?.record(forChatID: id)?.id ?? id
        }

        private func content(_ orbie: OrbieService, sidebarAvailable: Bool) -> some View {
            @Bindable var orbie = orbie
            return VStack(spacing: 0) {
                HStack(spacing: 12) {
                    if sidebarAvailable {
                        Button { showsSidebar.toggle() } label: { Label("Toggle conversations", symbol: .sidebarLeft) }
                            .labelStyle(.iconOnly).buttonStyle(.borderless)
                    }
                    OrbieChatPicker(items: conversations, selection: "orbie", title: "Orbie", subtitle: orbie.panelStatus.title, select: selectConversation)
                        .frame(maxWidth: 320, alignment: .leading)
                    Spacer()
                    if orbie.record?.creation != nil {
                        Button { Task { await openTerminal(orbie) } } label: { Label("Open Orbie Tab", symbol: .terminal) }
                            .labelStyle(.iconOnly).buttonStyle(.borderless).help("Open Orbie Tab")
                            .disabled(orbie.tabClosed).accessibilityIdentifier("orbie-open-agent")
                    }
                    Menu {
                        Button("Orbiters…") { showsTasks = true }.disabled(coordinator.orbiters == nil)
                            .accessibilityIdentifier("orbie-tasks")
                        Button("Original Replies") { originalRequestID = UUID() }
                        Button("Refresh") { Task { await orbie.refresh() } }.disabled(orbie.isBusy)
                        if coordinator.orbieSessionPlacementIssue != nil {
                            Button("Retry Grouping") { Task { await coordinator.refreshOrbieSessionPlacement() } }
                        }
                        if let record = orbie.record {
                            Toggle("Enabled on this Mac", isOn: Binding(get: { record.enabled }, set: { value in Task { await orbie.setEnabled(value) } }))
                                .disabled(orbie.isBusy)
                        }
                        if orbie.record?.creation != nil {
                            Button("Set Up Again…") { confirmsRebuild = true }.disabled(orbie.isBusy)
                        }
                        if orbie.record?.pendingMessageID != nil {
                            Button("Keep Draft and Clear Unstarted Request") { Task { await orbie.reviewUnstartedRequest() } }.disabled(orbie.isBusy)
                        }
                        Divider()
                        if let older = orbie.historyPage.olderPageEndID {
                            Button("Earlier Messages") { Task { await orbie.loadHistory(endingAt: older) } }
                        }
                        if let newer = orbie.historyPage.newerPageEndID {
                            Button("Newer Messages") { Task { await orbie.loadHistory(endingAt: newer) } }
                        }
                        Button("Latest Messages") { Task { await orbie.loadHistory(endingAt: nil) } }
                    } label: { Label("Conversation options", symbol: .ellipsis) }
                        .menuStyle(.borderlessButton).fixedSize().labelStyle(.iconOnly)
                }.padding(.horizontal, 20).padding(.vertical, 12)
                if orbie.record?.creation == nil {
                    Button("Create Orbie…") { prepareCreation(orbie) }.disabled(orbie.record == nil || orbie.isBusy)
                        .accessibilityIdentifier("orbie-create").padding()
                } else if orbie.canRestore {
                    AgentRoleResumeButton(tabClosed: orbie.tabClosed) { Task { await orbie.restoreOriginalConversation() } }.disabled(orbie.isBusy).padding(8)
                }
                if let issue = orbie.issue ?? orbie.legacyIssue ?? coordinator.orbieSessionPlacementIssue {
                    Text(issue).font(.caption).foregroundStyle(.secondary).textSelection(.enabled).padding(8)
                }
                if let availability = orbie.availability, !orbie.hasPendingMessage || orbie.isRestoring || orbie.instance?.readiness == .awaitingHuman {
                    Text(availability).font(.caption).foregroundStyle(.secondary).padding(8)
                }
                if orbie.historyPage.newerPageEndID != nil {
                    Button("Back to Latest Messages") { Task { await orbie.loadHistory(endingAt: nil) } }.font(.caption).padding(6)
                }
                OrbieConversationView(messages: orbie.historyPage.messages, title: "Orbie", onStop: { message in
                    Task { await orbie.endMessage(message) }
                }, onSelectOrbiter: selectConversation, originalRequestID: originalRequestID)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                VStack(spacing: 6) {
                    HStack(alignment: .bottom, spacing: 10) {
                        OrbiePanelComposer(text: $orbie.draft, focusID: "full-orbie", send: { send(orbie) }, dismiss: { }, accessibilityID: "orbie-draft", accessibilityLabel: "Message to Orbie")
                            .overlay(alignment: .topLeading) {
                                if orbie.draft.isEmpty {
                                    Text("Message Orbie…").foregroundStyle(.tertiary).padding(.top, 4).allowsHitTesting(false).accessibilityHidden(true)
                                }
                            }
                        OrbieSendButton(enabled: canSend(orbie)) { send(orbie) }
                            .accessibilityIdentifier("orbie-send")
                    }
                    HStack {
                        if let instance = orbie.instance {
                            AgentModelStatusBar(hostID: nil, paneID: instance.paneID, isVisible: true, compactPicker: $showsModelPicker, expectedInstance: instance)
                                .environment(coordinator.windowManager).environment(coordinator.settings).id(instance.id)
                        }
                        Spacer()
                        Text("⇧ Return for a new line").font(.caption2).foregroundStyle(.secondary)
                    }
                }.orbieComposerSurface().frame(maxWidth: 824).padding(.horizontal, 20).padding(.bottom, 16).padding(.top, 8)
            }
            .task(id: orbie.draft) {
                do { try await Task.sleep(for: .milliseconds(300)) } catch { return }
                await orbie.saveDraft()
            }
            .onDisappear { Task { await orbie.saveDraft() } }
        }

        private func canSend(_ orbie: OrbieService) -> Bool {
            !switchingModel && !orbie.isBusy && orbie.availability == nil && !orbie.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }

        private func send(_ orbie: OrbieService) {
            guard canSend(orbie) else { return }
            Task { await orbie.send() }
        }

        private func prepareCreation(_ orbie: OrbieService) {
            guard let record = orbie.record else { return }
            Task {
                do {
                    let options = try await coordinator.workflowAgentCreation(hostID: record.hostID)
                    let engines = options.agents.filter { ["codex", "claude-code", "traex"].contains($0.id) }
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
                } catch { self.error = error.localizedDescription }
            }
        }

        private func openTerminal(_ orbie: OrbieService) async {
            do { try await coordinator.openOrbieTerminal(openWindow: openWindow) }
            catch { self.error = error.localizedDescription }
        }
    }
#endif
