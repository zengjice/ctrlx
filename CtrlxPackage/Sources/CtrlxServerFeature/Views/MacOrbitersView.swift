import CtrlxCommon
import CtrlxNetworking
import CtrlxServerCore
import CtrlxServerRuntime
import CtrlxServerWorkflows
import SwiftUI

@MainActor
struct MacOrbitersView: View {
    enum CreationSource: Hashable, Sendable {
        case newConversation
        case fork
        case existingConversation
    }

    @Bindable var service: OrbiterService
    @Environment(AppCoordinator.self) private var coordinator
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openWindow) private var openWindow
    @State private var originalRequestID: UUID?
    @State private var selectedID: String?
    @State private var pagination = ChatPaginationState()
    @State private var refreshRevision = 0
    @State private var query = ""
    @State private var creationSource: CreationSource
    @State private var engineID: String?
    @State private var providerID: String?
    @State private var forkProvider: String?
    @State private var selectedConversationID: UUID?
    @State private var showsDirectories = false
    @State private var includeHidden: Bool
    @State private var isCreatingDirectory = false
    @State private var notice: String?
    @State private var files: AgentMaterialFiles?
    @State private var filePresenter = MacOrbieFilePresenter()
    private let requestedForkSource: AgentWorkflowInstance?

    init(
        service: OrbiterService, initialSelection: String? = nil,
        initialSource: CreationSource = .newConversation, requestedForkSource: AgentWorkflowInstance? = nil
    ) {
        self.service = service
        _selectedID = State(initialValue: initialSelection)
        _creationSource = State(initialValue: initialSource)
        _includeHidden = State(initialValue: FileOpeningPreferences.currentShowHiddenFilesByDefault())
        self.requestedForkSource = requestedForkSource
    }

    private var selectedRecord: OrbiterRecord? {
        selectedID.flatMap { service.record(forChatID: $0) }
    }

    private var engines: [RoomLaunchAgent] {
        coordinator.workflowAgentLaunchOptions().filter { OrbieChatWire.engineIDs.contains($0.id) }
    }

    private var selectedEngine: RoomLaunchAgent? {
        let options = engines
        return options.first { $0.id == engineID }
            ?? options.first { $0.id == AgentLaunchDefaults.pluginID }
            ?? options.first
    }

    private var forkEngine: RoomLaunchAgent? {
        let pluginID = requestedForkSource?.pluginID ?? coordinator.orbie?.instance?.pluginID ?? coordinator.orbie?.record?.creation?.pluginID
        return coordinator.localAgentLaunchAgents().first { $0.id == pluginID }
    }

    private var forkSourceProviderID: String? {
        let pluginID = forkEngine?.id
        let raw: String?
        if
            let paneID = requestedForkSource?.paneID ?? coordinator.orbie?.instance?.paneID,
            let live = coordinator.resolvePaneAccountIdentity(paneID: paneID).providerID,
            !live.isEmpty {
            raw = live
        } else if
            requestedForkSource == nil,
            let created = coordinator.orbie?.record?.creation?.providerID,
            !created.isEmpty {
            raw = created
        } else {
            raw = nil
        }
        guard let raw else { return nil }
        if pluginID == "antigravity", raw == "cli" {
            return "google"
        }
        return raw
    }

    private var availableConversations: [AgentWorkflowInstance] {
        let associated = Set(service.agents.compactMap(\.agentID) + [coordinator.orbie?.record?.target?.agentID].compactMap { $0 })
        return service.instances.filter { $0.capabilities != nil && !associated.contains($0.agentID) }
    }

    private var endpoint: OrbieChatEndpoint {
        coordinator.orbieChatEndpoint(orbiters: service)
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Orbiters").font(.title2.bold())
                Spacer()
                Button("Workflows…") {
                    coordinator.openMainWorkflows(source: .userSelection, openWindow: openWindow)
                }
                if coordinator.orbieSessionPlacementIssue != nil {
                    Button("Retry Grouping") { Task { await coordinator.refreshOrbieSessionPlacement() } }
                }
                Button {
                    Task {
                        await service.refresh()
                        refreshRevision += 1
                    }
                } label: { Label("Refresh", symbol: .arrowClockwise) }.labelStyle(.iconOnly)
                Button { dismiss() } label: { Label("Close", symbol: .xmark) }.labelStyle(.iconOnly).keyboardShortcut(.cancelAction)
            }.padding()
            Divider()
            HSplitView {
                VStack(alignment: .leading) {
                    TextField("Find Orbiter or project", text: $query).accessibilityIdentifier("orbiter-search")
                    List(selection: $selectedID) {
                        ForEach(service.agents.filter { query.isEmpty || "\($0.title) \($0.directory)".localizedStandardContains(query) }) { record in
                            VStack(alignment: .leading, spacing: 4) {
                                Text(record.title).font(.headline)
                                if record.creation?.vocabularyTask != nil {
                                    Text("Built-in · Vocabulary").font(.caption).foregroundStyle(.secondary)
                                }
                                Text(record.directory).font(.caption).lineLimit(1).truncationMode(.middle)
                                Text(record.agentID.map { service.restoringAgents.contains($0) } == true ? "Restoring…" : service.currentInstance(record)?.readiness.rawValue ?? "Unavailable").font(.caption).foregroundStyle(.secondary)
                            }.tag(record.id)
                        }
                    }
                    if selectedRecord != nil {
                        Button("New Orbiter…") {
                            notice = nil
                            creationSource = .newConversation
                            selectedID = nil
                        }.accessibilityIdentifier("orbiter-new-draft")
                    }
                }.padding().frame(minWidth: 220, maxWidth: 300)
                VStack(alignment: .leading, spacing: 14) {
                    if let issue = service.issue ?? coordinator.orbieSessionPlacementIssue {
                        Text(issue).foregroundStyle(.red).textSelection(.enabled)
                    }
                    if let notice {
                        Text(notice).textSelection(.enabled)
                    }
                    if let record = selectedRecord {
                        details(record)
                    } else {
                        ScrollView { draftForm }
                    }
                }.padding().frame(minWidth: 400, maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }
        }
        .frame(minWidth: 740, minHeight: 620)
        .environment(\.agentModelSwitches, coordinator.agentModelSwitches)
        .environment(\.agentChatQuickPhrases, coordinator.settings.quickPhrases)
        .environment(\.agentChatVoiceCorrection, coordinator.settings.voiceCorrection)
        .task(id: service.agents.count) {
            await coordinator.configureLocalOrbieDrafts(orbiters: service)
        }
        .task(id: selectedRecord == nil) {
            while !Task.isCancelled {
                await service.refresh()
                do { try await Task.sleep(for: .seconds(3)) } catch { return }
            }
        }
        .onChange(of: selectedRecord?.id) { old, id in
            if let id, id != selectedID {
                selectedID = id
            }
            if old != id {
                pagination = ChatPaginationState()
            }
        }
        .task(id: service.draft) { await saveCreationFormAfterEditing() }
        .onDisappear { Task { await service.saveDrafts() } }
        .task(id: filePresenter.request) {
            guard let request = filePresenter.request else { return }
            do {
                notice = nil
                try await filePresenter.open(request, endpoint: endpoint, coordinator: coordinator, openWindow: openWindow)
            } catch is CancellationError { }
            catch { notice = error.localizedDescription }
        }
        .sheet(item: $files) { AgentMaterialFilesView(files: $0) }
        .sheet(item: $filePresenter.files) { AgentMaterialFilesView(files: $0) }
        .sheet(item: $filePresenter.artifact, onDismiss: { filePresenter.handlePreviewDismissed() }) { preview in
            TerminalArtifactPreviewSheet(preview: preview) { link in
                filePresenter.scheduleAfterPreview(link)
            }
        }
    }

    private var draftForm: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("New Orbiter").font(.title2.bold())
            Picker("Source", selection: $creationSource) {
                Text("New Conversation").tag(CreationSource.newConversation)
                Text(requestedForkSource.map { "Fork \($0.displayName)" } ?? "Fork Orbie").tag(CreationSource.fork)
                Text("Use Existing Conversation").tag(CreationSource.existingConversation)
            }
            .accessibilityIdentifier("orbiter-source")
            .onChange(of: creationSource) { notice = nil }
            .disabled(isCreatingDirectory)

            if creationSource == .existingConversation {
                existingConversationForm
            } else {
                newConversationForm
            }
        }
        .textFieldStyle(.roundedBorder)
        .disabled(service.isBusy)
        .onChange(of: selectedEngine?.id, initial: true) { providerID = selectedEngine?.initialProviderID }
        .onChange(of: forkEngine?.id, initial: true) { forkProvider = forkSourceProviderID }
        .onChange(of: forkSourceProviderID) { forkProvider = forkSourceProviderID }
    }

    private var newConversationForm: some View {
        let engine = creationSource == .fork ? forkEngine : selectedEngine
        let alreadyRecorded = service.agents.contains { $0.creation?.id == service.draft.id }
        return VStack(alignment: .leading, spacing: 12) {
            TextField("Orbiter name", text: $service.draft.title).accessibilityIdentifier("orbiter-title")
            Text("Initial message").font(.headline)
            TextEditor(text: $service.draft.goal).accessibilityIdentifier("orbiter-goal").frame(height: 100).border(.quaternary)
            TextField("Project folder", text: $service.draft.directory).accessibilityIdentifier("orbiter-directory")
            DisclosureGroup("Choose Folder…", isExpanded: $showsDirectories) {
                if showsDirectories {
                    RoomDirectoryBrowser(
                        path: $service.draft.directory,
                        source: coordinator.workflowAgentDirectorySource,
                        includeHidden: $includeHidden,
                        isCreatingDirectory: $isCreatingDirectory
                    )
                }
            }
            DisclosureGroup("Source and selected materials") {
                TextField("Source (optional)", text: $service.draft.source)
                TextEditor(text: $service.draft.materials).frame(height: 100).border(.quaternary)
            }
            launchOptions(engine)
            Button("Create Orbiter") {
                guard let engine else { return }
                let fork = creationSource == .fork
                let provider = fork ? forkProvider : engine.providerID(for: providerID)
                perform {
                    selectedID = try await service.create(pluginID: engine.id, providerID: provider, fork: fork, requestedSource: fork ? requestedForkSource : nil)
                }
            }
            .buttonStyle(.borderedProminent)
            .disabled(engine == nil || isCreatingDirectory || alreadyRecorded)
            .accessibilityIdentifier("orbiter-create")
            if alreadyRecorded {
                Text("This creation is already recorded. Select the existing Orbiter to check its tab.").foregroundStyle(.secondary)
                Button("Start Another Draft") { service.draft = OrbiterDraft() }
            }
        }
    }

    @ViewBuilder
    private func launchOptions(_ engine: RoomLaunchAgent?) -> some View {
        if let engine {
            if creationSource == .fork {
                LabeledContent("Engine", value: engine.name)
                if !engine.providers.isEmpty {
                    forkProviderPicker(engine, selection: $forkProvider)
                }
            } else {
                Picker("Engine", selection: Binding(get: { selectedEngine?.id }, set: { engineID = $0 })) {
                    ForEach(engines) { Text($0.name).tag(Optional($0.id)) }
                }.accessibilityIdentifier("orbiter-engine")
                if !engine.providers.isEmpty {
                    AgentLaunchProviderPicker(agent: engine, selection: $providerID)
                        .accessibilityIdentifier("orbiter-provider")
                }
            }
        } else {
            Text(creationSource == .fork ? "A source conversation with a supported engine is required to fork." : "No supported engines are available. Check Settings → Agents.")
                .foregroundStyle(.secondary)
        }
    }

    private func forkProviderPicker(_ engine: RoomLaunchAgent, selection: Binding<String?>) -> some View {
        let sourceSettings = AgentForkPreparation.SourceSettings(providerID: forkSourceProviderID, modelSelection: nil)
        let cliOptionLabel = AgentForkPanel.cliConfigurationOptionLabel(
            providers: engine.providers,
            sourceSettings: sourceSettings,
            selectedProviderID: selection.wrappedValue,
            isCrossAgentHandoff: false
        )
        return Picker("Provider", selection: selection) {
            ForEach(engine.providers) { Text($0.name).tag(Optional($0.id)) }
            if let sourceID = forkSourceProviderID, !engine.providers.contains(where: { $0.id == sourceID }) {
                Text(AgentForkPanel.fallbackProviderDisplayName(for: sourceID, pluginID: engine.id)).tag(Optional(sourceID))
            }
            if let cliOptionLabel {
                Text(cliOptionLabel).tag(String?.none)
            }
        }.accessibilityIdentifier("orbiter-provider")
    }

    private var existingConversationForm: some View {
        let options = availableConversations
        let selected = options.first { $0.id == selectedConversationID }
        return VStack(alignment: .leading, spacing: 12) {
            if options.isEmpty {
                Text("No conversations are available to add.").foregroundStyle(.secondary)
            } else {
                Picker("Conversation", selection: Binding(get: { selected?.id }, set: { selectedConversationID = $0 })) {
                    Text("Choose a conversation").tag(UUID?.none)
                    ForEach(options) { Text("\($0.displayName) · \($0.workingDirectory)").tag(Optional($0.id)) }
                }.accessibilityIdentifier("orbiter-conversation")
            }
            Button("Add to Orbiters") {
                guard let selected else { return }
                perform { selectedID = try await service.associate(selected) }
            }
            .buttonStyle(.borderedProminent)
            .disabled(selected == nil)
            .accessibilityIdentifier("orbiter-associate")
        }
    }

    private func details(_ record: OrbiterRecord) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(record.title).font(.title2.bold())
            if let task = record.creation?.vocabularyTask {
                Text("Built-in vocabulary collection · v\(task.version)").font(.caption).foregroundStyle(.secondary)
                Text("\(task.input.terms.count) explicit terms · \(task.input.projectDirectory ?? "Global vocabulary")").font(.caption).textSelection(.enabled)
            }
            Text(record.directory).font(.caption).textSelection(.enabled)
            if record.legacyRunIDs?.isEmpty == false {
                Text("Some older records remain in Workflows for review. Their messages and materials have not been deleted.").foregroundStyle(.secondary)
            }
            if let reason = service.availability(record) {
                Text(reason).foregroundStyle(.secondary)
            }
            HStack {
                if let agentID = record.agentID, service.currentInstance(record) == nil {
                    if !service.restoringAgents.contains(agentID) {
                        AgentRoleResumeButton(tabClosed: service.closedAgents.contains(agentID)) {
                            perform {
                                try await service.restoreOriginalConversation(record.id)
                                refreshRevision += 1
                            }
                        }.disabled(service.isBusy)
                    }
                }
                Button("Open Orbiter Tab") { perform { try await coordinator.openOrbiter(record.id, openWindow: openWindow) } }
                    .disabled(record.agentID.map { service.closedAgents.contains($0) } ?? true)
                    .accessibilityIdentifier("orbiter-open-tab")
                Menu {
                    Button("Original Replies") { originalRequestID = UUID() }
                } label: { Label("Reply options", symbol: .ellipsis) }.labelStyle(.iconOnly)
                if !record.materialsDirectories.isEmpty {
                    Menu("Open Materials") {
                        ForEach(record.materialsDirectories, id: \.self) { path in
                            Button(path) { files = .init(directory: path) }
                        }
                    }
                }
            }
            Divider()
            OrbieChatShell(
                endpoint: endpoint,
                conversationID: record.id,
                expectedHostID: service.interaction.catalog.hostID,
                expectedCreationID: record.creation?.id,
                expectedInstance: service.currentInstance(record),
                title: record.title,
                drafts: coordinator.localOrbieDrafts,
                modelSwitchHostID: nil,
                pagination: $pagination,
                isVisible: true,
                isActive: true,
                autoFocus: false,
                draftAccessibilityID: "orbiter-draft",
                sendAccessibilityID: "orbiter-send",
                originalRequestID: originalRequestID,
                refreshRevision: refreshRevision,
                paneForInstance: { $0.flatMap { coordinator.windowManager.paneStates[$0.paneID] } },
                acknowledge: { coordinator.acknowledgeLocalAgentReply($0) },
                openTerminal: { perform { try await coordinator.openOrbiter(record.id, openWindow: openWindow) } },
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
                onConversationRedirect: { canonical in
                    if selectedID != canonical {
                        selectedID = canonical
                    }
                },
                onRoleAction: { id, action, state in
                    handleRoleAction(id, action, state)
                }
            )
            .id(record.id)
            .frame(minHeight: 280, maxHeight: .infinity)
        }
    }

    private func handleRoleAction(_ id: UUID, _ action: String, _ state: OrbieChatSnapshot) {
        switch action {
        case "give":
            perform {
                let response = try await endpoint.request(.report(conversationID: state.conversationID, messageID: id), hostID: state.hostID)
                guard let report = response.report else { throw AgentWorkflowError("This Orbiter has no verified reply to share.") }
                try coordinator.stageLocalOrbieReport(report)
                notice = "Reply added to Orbie’s draft. Review it before sending."
            }
        case "attachments":
            perform {
                try await MacOrbieFilePresenter.revealAttachments(endpoint: endpoint, conversationID: state.conversationID, hostID: state.hostID, messageID: id)
            }
        default:
            if action.hasPrefix("orbiter:") {
                selectedID = String(action.dropFirst("orbiter:".count))
            } else if action.hasPrefix("workflow-run:"), let runID = UUID(uuidString: String(action.dropFirst("workflow-run:".count))) {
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

    private func saveCreationFormAfterEditing() async {
        do {
            try await Task.sleep(for: .milliseconds(300))
            try Task.checkCancellation()
        } catch { return }
        await service.saveDrafts()
    }

    private func perform(_ operation: @escaping @MainActor () async throws -> Void) {
        notice = nil
        Task { do { try await operation() } catch { notice = error.localizedDescription } }
    }
}

struct AgentMaterialFiles: Identifiable {
    let id = UUID()
    let directory: String
    var reveal: String?
}

@MainActor
struct AgentMaterialFilesView: View {
    let files: AgentMaterialFiles
    @Environment(\.dismiss) private var dismiss
    @State private var browser = FileBrowserState()
    @State private var tabs = RoomFileTabsState()

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text(files.directory).textSelection(.enabled).lineLimit(1).truncationMode(.middle)
                Spacer()
                Button("Close") { dismiss() }.keyboardShortcut(.cancelAction)
            }.padding()
            Divider()
            FileBrowserView(directoryPath: files.directory, state: browser, sessionTabs: tabs) { path in
                browser.pendingRevealPath = path
            }
        }.frame(minWidth: 800, minHeight: 600)
            .task { browser.pendingRevealPath = files.reveal }
    }
}
