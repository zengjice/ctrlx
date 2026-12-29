#if os(macOS)
    import AntigravityPluginCore
    import AppKit
    import ClaudeCodePluginCore
    import CodexPluginCore
    import CtrlxCommon
    import CtrlxEncryption
    import CtrlxNetworking
    import CtrlxPluginProtocol
    import CtrlxVaultCore
    import CtrlxVaultProtocol
    import Dependencies
    import SwiftUI
    import UniformTypeIdentifiers

    // MARK: - AgentsSettingsView

    /// Settings tab listing all registered agent plugins (Claude Code, Codex CLI, …)
    /// with a menu picker and per-agent form. Thin MV view — all data/actions go
    /// through `AppCoordinator`.
    public struct AgentsSettingsView: View {
        @Environment(AppCoordinator.self) private var coordinator
        @Bindable private var drafts: SettingsDrafts

        private var selectedPluginID: String {
            get { drafts.selectedPluginID }
            nonmutating set { drafts.selectedPluginID = newValue }
        }

        /// Single source-of-truth driving the Add-Plugin sheet (URL or zip). Two
        /// sibling `.sheet` modifiers can be flaky on macOS (one may fail to
        /// present), so both flows funnel through one `.sheet(item:)`.
        @State private var addPlugin: AddPluginPresentation?
        @State private var pluginToRemove: String?
        @State private var showRemoveConfirmation = false

        struct LaunchDefaultProviderEntry: Equatable, Identifiable {
            let providerID: String?
            let title: String
            var id: String { providerID ?? "__cli_default__" }
        }

        static func launchDefaultProviderEntries(
            pluginID: String,
            builtInProvider: AgentProviderOption?,
            managedOptions: [AgentProviderOption],
            customProviders: [(id: String, name: String)],
            currentDefaultProviderID: String?,
            showLegacyGeminiEntry: Bool
        ) -> [LaunchDefaultProviderEntry] {
            var entries: [LaunchDefaultProviderEntry] = []
            if builtInProvider == nil {
                entries.append(.init(providerID: nil, title: "Current CLI configuration"))
            }
            if let builtInProvider {
                entries.append(.init(providerID: builtInProvider.id, title: builtInProvider.name))
            }
            entries.append(contentsOf: managedOptions.map {
                .init(providerID: $0.id, title: $0.name)
            })
            if pluginID == AntigravityPluginCore.pluginID,
               currentDefaultProviderID == AntigravitySettings.adcProviderID {
                entries.append(.init(
                    providerID: AntigravitySettings.adcProviderID,
                    title: AntigravitySettings.adcProvider.name
                ))
            }
            entries.append(contentsOf: customProviders.map {
                .init(providerID: $0.id, title: $0.name.isEmpty ? "Unnamed Provider" : $0.name)
            })
            if showLegacyGeminiEntry {
                entries.append(.init(
                    providerID: AntigravitySettings.legacyGeminiProviderID,
                    title: AntigravitySettings.legacyGeminiProvider.name
                ))
            }
            return entries
        }

        static func deleteProviderConfirmationMessage(
            providerName: String,
            pluginID: String,
            builtInProvider: AgentProviderOption?
        ) -> String {
            let fallbackDestination: String = switch pluginID {
            case CodexPluginCore.pluginID: "your native codex CLI environment"
            case ClaudeCodePluginCore.pluginID: "your native claude CLI environment"
            case AntigravityPluginCore.pluginID: "your native agy CLI environment"
            default: builtInProvider?.name ?? "the current CLI configuration"
            }
            return "This removes \(providerName), its stored API key and its model shortcuts. If it is the launch default, launches using the default will return to \(fallbackDestination)."
        }

        public init() {
            self.drafts = SettingsDrafts()
        }

        init(drafts: SettingsDrafts) {
            self.drafts = drafts
        }

        public var body: some View {
            VStack(spacing: 0) {
                // Restart-required banner: one line per applied update, until
                // the app restarts (restarting IS the remedy — state is in-memory).
                if
                    let updateManager = coordinator.pluginUpdateManager,
                    !updateManager.restartNotices.isEmpty {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(updateManager.restartNotices) { notice in
                            Label(restartText(notice), symbol: .exclamationmarkTriangle)
                                .foregroundStyle(.orange)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal)
                    .padding(.top, 12)
                    .accessibilityIdentifier("pluginRestartBanner")
                }

                let agents = coordinator.agentPluginList()

                // A menu keeps additional Agent names from widening the window.
                if agents.count > 1 {
                    Picker("Agent", selection: $drafts.selectedPluginID) {
                        ForEach(agents) { agent in
                            Text(agent.name).tag(agent.id)
                        }
                    }
                    .pickerStyle(.menu)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityIdentifier("agentPicker")
                    .padding()
                }

                if selectedPluginID.isEmpty {
                    ContentUnavailableView {
                        Label("No Agents Available", symbol: .puzzlepiece)
                    } description: {
                        Text("Add an Agent plugin to configure it here.")
                    }
                } else {
                    PluginAgentForm(
                        pluginID: selectedPluginID,
                        commandDraft: commandDraftBinding(for: selectedPluginID),
                        onRemove: {
                            pluginToRemove = selectedPluginID
                            showRemoveConfirmation = true
                        },
                        onReviewUpdate: { url in
                            addPlugin = .urlPrefilled(url.absoluteString)
                        }
                    )
                    .id(selectedPluginID)
                }

                Divider()

                // Toolbar row at the bottom of the tab
                HStack {
                    Button {
                        addPlugin = .url
                    } label: {
                        Label("Add Plugin from URL…", symbol: .arrowDownCircle)
                    }
                    .buttonStyle(.borderless)
                    .accessibilityIdentifier("addPluginFromURL")

                    Button {
                        chooseZip()
                    } label: {
                        Label("Install from Zip…", symbol: .docZipper)
                    }
                    .buttonStyle(.borderless)
                    .accessibilityIdentifier("installPluginFromZip")

                    Spacer()
                }
                .padding(.horizontal)
                .padding(.vertical, 8)
            }
            .frame(minWidth: 500, minHeight: 400)
            .sheet(item: $addPlugin) { presentation in
                switch presentation {
                case .url:
                    AddPluginSheet()
                case let .zip(url):
                    AddPluginSheet(source: .zip(url))
                case let .urlPrefilled(urlString):
                    AddPluginSheet(initialURLString: urlString)
                }
            }
            .confirmationDialog(
                "Remove Plugin",
                isPresented: $showRemoveConfirmation,
                presenting: pluginToRemove
            ) { id in
                Button("Remove \"\(pluginDisplayName(id))\"", role: .destructive) {
                    Task {
                        await performRemove(id: id)
                    }
                }
                Button("Cancel", role: .cancel) {
                    pluginToRemove = nil
                }
            } message: { id in
                Text("This will uninstall the \"\(pluginDisplayName(id))\" plugin and delete its files. This cannot be undone.")
            }
            .task(id: coordinator.pluginCatalogRevision) {
                if let requested = coordinator.agentSettingsSelection {
                    selectedPluginID = requested
                    coordinator.agentSettingsSelection = nil
                }
                // Set initial selection once (only when empty to avoid overwriting
                // a user change that races with the first render).
                if
                    selectedPluginID.isEmpty,
                    let defaultID = AgentLaunchDefaults.selectedID(availableIDs: coordinator.agentPluginList().map(\.id)) {
                    selectedPluginID = defaultID
                }
            }
            // Auto-select a freshly installed plugin in the picker.
            .onChange(of: coordinator.lastInstalledPluginID) { _, newID in
                if let newID {
                    selectedPluginID = newID
                }
            }
            .onChange(of: coordinator.agentSettingsSelection) { _, newID in
                if let newID {
                    selectedPluginID = newID
                    coordinator.agentSettingsSelection = nil
                }
            }
        }

        // MARK: - Helpers

        private func commandDraftBinding(for id: String) -> Binding<String?> {
            Binding(get: { drafts.agentCommands[id] }, set: { drafts.agentCommands[id] = $0 })
        }

        private func pluginDisplayName(_ id: String) -> String {
            coordinator.agentPluginList().first { $0.id == id }?.name ?? id
        }

        private func restartText(_ notice: PluginRestartNotice) -> String {
            // needsAppRestart == false ⇒ the sidecar was hot-swapped while no
            // sessions were active, so there is nothing to tell the user to
            // restart — just report the update.
            notice.needsAppRestart
                ? "\(notice.displayName) updated to \(notice.newVersion) — restart CtrlX and your \(notice.displayName) sessions"
                : "\(notice.displayName) updated to \(notice.newVersion)"
        }

        /// Present an open panel for a local `.zip` bundle; on selection, trigger
        /// the trust + install sheet for that zip.
        @MainActor
        private func chooseZip() {
            let panel = NSOpenPanel()
            panel.canChooseFiles = true
            panel.canChooseDirectories = false
            panel.allowsMultipleSelection = false
            panel.allowedContentTypes = [.zip]
            panel.message = "Select a plugin .zip bundle"
            panel.prompt = "Choose"

            if panel.runModal() == .OK, let url = panel.url {
                addPlugin = .zip(url)
            }
        }

        @MainActor
        private func performRemove(id: String) async {
            _ = await coordinator.removePlugin(id: id, deleteState: true)
            // If the removed plugin was selected, prefer Codex among the remaining agents.
            if selectedPluginID == id {
                selectedPluginID = AgentLaunchDefaults.selectedID(
                    availableIDs: coordinator.agentPluginList().map(\.id).filter { $0 != id }
                ) ?? ""
            }
            pluginToRemove = nil
        }
    }

    // MARK: - AddPluginPresentation

    /// Single source-of-truth for the Add-Plugin `.sheet(item:)`: either the
    /// URL-entry flow or a chosen local `.zip`.
    private enum AddPluginPresentation: Identifiable {
        case url
        case zip(URL)
        case urlPrefilled(String)

        var id: String {
            switch self {
            case .url: "url"
            case let .zip(url): "zip:\(url.path)"
            case let .urlPrefilled(string): "url:\(string)"
            }
        }
    }

    // MARK: - PluginAgentForm

    /// Per-agent settings form. Decodes the correct typed-settings struct (switching
    /// on pluginID), renders shared field UI, and re-encodes + persists on every
    /// change. Config-folder rows appear below with Install/Uninstall actions.
    private struct PluginAgentForm: View {
        let pluginID: String
        @Binding var commandDraft: String?
        /// Invoked when the user taps "Remove Plugin…". The parent owns the
        /// confirmation dialog and selection reset, since removal mutates the
        /// outer `selectedPluginID`.
        let onRemove: () -> Void
        /// Invoked from the source-changed "Review…" button with the plugin's
        /// manifest URL; the parent presents the trust sheet prefilled.
        let onReviewUpdate: (URL) -> Void

        @Environment(AppCoordinator.self) private var coordinator
        @Environment(\.openWindow) private var openWindow
        @Environment(\.settingsSearchSection) private var searchSection
        @Environment(\.settingsSearchRequestID) private var searchRequestID
        @State private var advancedExpanded = false

        // The decoded field values (shared between both concrete types)
        @State private var commandPath = ""
        @State private var isApplyingCommand = false
        @State private var commandApplied = false
        @State private var providerToDelete: AgentProviderDraft?
        @State private var showDeleteProviderConfirmation = false
        @State private var nativeMode = ""
        @State private var nativeAgent = ""
        @State private var nativeAuthentication = ""
        @State private var hasLegacyAntigravityGeminiKey = false
        @State private var autoRun = true
        @State private var logLevel: LogLevel = .info
        @State private var closePaneOnSessionEnd = false
        @State private var additionalConfigFolders: [String] = []
        @State private var providers: [AgentProviderDraft] = []
        @State private var defaultProviderID: String?
        @State private var providerEditor: AgentProviderEditorPresentation?
        @State private var modelShortcutDefaults: [String: AgentModelShortcuts] = [:]
        @State private var modelShortcutProvider: AgentProviderModelShortcutPresentation?
        // Managed subscription account sheets & dialogs (codex / claude-code)
        @State private var showAddManagedAccountSheet = false
        @State private var accountToRename: ManagedAccountProfile?
        @State private var renameAccountDraft = ""
        @State private var accountToRemove: ManagedAccountProfile?
        @State private var showRemoveAccountConfirmation = false
        @State private var vaultStatus: VaultCapabilityStatus = .unavailable(reason: .helperNotFound)
        @State private var migratingProviderID: String?
        @State private var switchingStandaloneGeminiPolicy = false
        @State private var syncingVaultProviderID: String?
        // Codex-only: point Codex's OTLP export at the loopback receiver (#602).
        @State private var exportTelemetry = true
        // Claude-only: verify Stop hooks with Apple Intelligence (#644).
        @State private var detectFalseStops = true
        /// Whether the "what does this do?" popover for the completion-check
        /// toggle is showing.
        @State private var showDetectFalseStopsInfo = false
        /// Whether the on-device model can actually classify on this Mac —
        /// probed on load so the toggle renders its real state (disabled +
        /// caption when the check would be inert) instead of a live-looking
        /// switch that silently does nothing.
        @State private var detectFalseStopsAvailability: StopFinalityAvailability = .available

        @Dependency(StopFinalityClassifier.self) private var stopFinalityClassifier
        @Dependency(SecretsService.self) private var secrets

        /// Whether the agent binary was not found
        @State private var agentUnavailable = false
        @State private var availabilityError: String?

        /// Inline write error
        @State private var writeError: String?

        /// Prevent persisting while we're still loading
        @State private var isLoaded = false

        var body: some View {
            Form {
                Section("Status") {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("CLI").font(.headline)
                        LabeledContent("Status") {
                            if !isLoaded {
                                ProgressView().controlSize(.small)
                            } else {
                                Label(availabilityError != nil ? "Could not check" : agentUnavailable ? "Not found" : "Available", symbol: agentUnavailable || availabilityError != nil ? .exclamationmarkTriangle : .checkmarkCircle)
                                    .foregroundStyle(agentUnavailable || availabilityError != nil ? .orange : .secondary)
                            }
                        }
                        if let agent = InstallableAgentCLI(rawValue: pluginID) {
                            AgentCLIUpdateRows(agent: agent)
                            Button("Agent Setup…") {
                                coordinator.agentCLIInstallations?.dismissStartupPrompt()
                                coordinator.agentCLIInstallations?.refresh()
                                openWindow(id: "agent-cli-setup")
                            }
                            .disabled(coordinator.agentCLIInstallations == nil)
                            .accessibilityIdentifier("agentCLISetupButton")
                        }
                    }
                    .accessibilityIdentifier("agentCLIStatus-\(pluginID)")
                    .settingsAnchor(.agentCLI)

                    VStack(alignment: .leading, spacing: 8) {
                        Text("CtrlX Plugin").font(.headline)
                        configFolderRow(path: defaultConfigRoot, removable: false)
                    }
                    .accessibilityIdentifier("agentPluginStatus-\(pluginID)")
                }
                .settingsAnchor(.agentStatus)

                // Inline write-error banner
                if let writeError {
                    Section {
                        Label(writeError, symbol: .exclamationmarkCircleFill)
                            .foregroundStyle(.red)
                            .accessibilityIdentifier("agentWriteError-\(pluginID)")
                    }
                }

                // Command + Browse
                Section("Command") {
                    HStack {
                        TextField("Command path", text: Binding(
                            get: { commandDraft ?? commandPath },
                            set: { value in
                                guard value != (commandDraft ?? commandPath) else { return }
                                commandDraft = value
                                commandApplied = false
                            }
                        ))
                        .textFieldStyle(.roundedBorder)
                        .onSubmit { Task { await applyCommand() } }
                        .onExitCommand { commandDraft = nil
                            writeError = nil
                            commandApplied = false
                        }
                        .accessibilityIdentifier("agentCommandPath-\(pluginID)")
                        Button("Browse…") {
                            browseForCommand()
                        }
                        Button(isApplyingCommand ? "Applying…" : "Apply") {
                            Task { await applyCommand() }
                        }
                        .disabled(commandDraft == nil || commandDraft == commandPath)
                        .accessibilityIdentifier("agentApplyCommand-\(pluginID)")
                    }
                    Text(commandApplied ? "Command path saved." : "Apply to save. Drafts are kept when switching pages or Agents and discarded when this window closes. Escape reverts this field.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                .settingsAnchor(.agentCommand)

                // Subscription Accounts (Codex, Claude Code & Antigravity)
                if ManagedAccountPlugin(rawValue: pluginID) != nil {
                    managedAccountsSection
                }

                // Providers
                if ManagedAccountPlugin(rawValue: pluginID) != nil || pluginID == "traex" {
                    providerSettingsSection
                }

                if pluginID == AntigravityPluginCore.pluginID {
                    Section("Antigravity launch") {
                        Picker("Execution mode", selection: $nativeMode) {
                            Text("Current CLI configuration").tag("")
                            Text("Auto").tag("auto")
                            Text("Accept edits").tag("accept-edits")
                            Text("Plan").tag("plan")
                        }
                        .onChange(of: nativeMode) { persist() }
                        HStack {
                            TextField("Native agent name (optional)", text: $nativeAgent).onSubmit { persist() }
                            Button("Apply") { persist() }
                        }
                        Text("Applies to new sessions, including those started from paired devices. Use the exact name shown by agy agents. Existing sessions keep their current mode and agent.")
                            .font(.caption).foregroundStyle(.secondary)
                        if defaultProviderID == AntigravitySettings.adcProviderID {
                            Text("Application Default Credentials (ADC) uses Google credentials configured on this Host; CtrlX stores only their location. Default ~/.gemini sign-in remains owned by the native agy CLI.")
                                .font(.caption).foregroundStyle(.secondary)
                        } else {
                            Text("Default ~/.gemini sign-in remains owned by the native agy CLI.")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }

                // Behaviour
                Section("Behaviour") {
                    Toggle("Auto-run \(agentDisplayName) in project folders", isOn: $autoRun)
                        .onChange(of: autoRun) { _, _ in persist() }
                        .accessibilityIdentifier("agentAutoRun-\(pluginID)")

                    Toggle("Close tab when \(agentDisplayName) exits", isOn: $closePaneOnSessionEnd)
                        .onChange(of: closePaneOnSessionEnd) { _, _ in persist() }
                        .accessibilityIdentifier("agentClosePane-\(pluginID)")

                    Toggle("Enable Yolo Mode by default", isOn: Binding(
                        get: { coordinator.settings.yoloModeDefaultPluginIDs.contains(pluginID) },
                        set: { enabled in
                            if enabled {
                                coordinator.settings.yoloModeDefaultPluginIDs.insert(pluginID)
                            } else {
                                coordinator.settings.yoloModeDefaultPluginIDs.remove(pluginID)
                            }
                        }
                    ))
                    .accessibilityIdentifier("agentDefaultYolo-\(pluginID)")
                    Text("Automatically approve supported permission requests for new \(agentDisplayName) sessions on this Mac. Existing sessions keep their current Yolo Mode setting. Questions and plan approvals still require your response.")
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    // Claude-only: Claude can fire a Stop hook while a background
                    // task or cron is still pending. When on, on-device Apple
                    // Intelligence judges whether the last message really reads as
                    // finished, and keeps the session "working" if it doesn't (#644).
                    // The ⓘ button (right of the label, not the switch) opens a
                    // popover with the full explanation; the hover tooltip carries
                    // the same copy for mouse users. Explicit row layout — text +
                    // button siblings, switch pushed trailing via `labelsHidden` —
                    // so the button's clicks can't be swallowed by a toggle label.
                    if pluginID == "claude-code" {
                        VStack(alignment: .leading, spacing: 4) {
                            HStack(spacing: 6) {
                                Text("Verify completion with Apple Intelligence")
                                    .foregroundStyle(detectFalseStopsAvailability.disablesToggle ? .secondary : .primary)
                                Button {
                                    showDetectFalseStopsInfo = true
                                } label: {
                                    Symbols.infoCircle.image
                                        .foregroundStyle(.secondary)
                                }
                                .buttonStyle(.borderless)
                                .accessibilityLabel("About completion verification")
                                .accessibilityIdentifier("agentDetectFalseStopsInfo-\(pluginID)")
                                .popover(isPresented: $showDetectFalseStopsInfo, arrowEdge: .bottom) {
                                    VStack(alignment: .leading, spacing: 8) {
                                        Text("Verify completion with Apple Intelligence")
                                            .font(.headline)
                                        Text(detectFalseStopsHelp)
                                            .font(.callout)
                                            .foregroundStyle(.secondary)
                                            .fixedSize(horizontal: false, vertical: true)
                                    }
                                    .padding(16)
                                    .frame(width: 340)
                                }
                                Spacer()
                                Toggle("Verify completion with Apple Intelligence", isOn: $detectFalseStops)
                                    .labelsHidden()
                                    .disabled(detectFalseStopsAvailability.disablesToggle)
                                    .onChange(of: detectFalseStops) { _, _ in persist() }
                                    .accessibilityIdentifier("agentDetectFalseStops-\(pluginID)")
                                    .help(detectFalseStopsHelp)
                            }
                            // Why the check is inert on this Mac (pre-26 OS, Apple
                            // Intelligence off, model downloading). The ⓘ popover
                            // stays clickable so the explanation is reachable even
                            // when the toggle is disabled.
                            if let caption = detectFalseStopsAvailability.settingsCaption {
                                Text(caption)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                                    .accessibilityIdentifier("agentDetectFalseStopsCaption-\(pluginID)")
                            }
                        }
                    }
                }

                .settingsAnchor(.agentBehavior)

                // Updates (URL-installed plugins only — bundled and
                // folder-dropped plugins have no update source)
                if
                    let updateManager = coordinator.pluginUpdateManager,
                    updateManager.isUpdatable(pluginID) {
                    Section("Updates") {
                        Toggle(
                            "Check for updates automatically",
                            isOn: Binding(
                                get: { updateManager.autoUpdateEnabled(pluginID) },
                                set: { updateManager.setAutoUpdate(pluginID, enabled: $0) }
                            )
                        )
                        .accessibilityIdentifier("agentAutoUpdate-\(pluginID)")

                        HStack(spacing: 8) {
                            Button("Check Now") {
                                updateManager.checkNow(pluginID)
                            }
                            .disabled(updateManager.inlineStatus[pluginID] == .checking)
                            .accessibilityIdentifier("agentCheckUpdates-\(pluginID)")

                            if updateManager.inlineStatus[pluginID] == .checking {
                                ProgressView()
                                    .controlSize(.small)
                            }

                            Spacer()

                            if let lastCheck = updateManager.lastCheckDate {
                                Text("Last checked \(lastCheck, format: .relative(presentation: .named))")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }

                        updateStatusRow(updateManager)
                    }
                    .settingsAnchor(.agentUpdates)
                }

                Section {
                    DisclosureGroup("Advanced", isExpanded: $advancedExpanded) {
                        Picker("Log level", selection: $logLevel) {
                            ForEach(LogLevel.allCases, id: \.self) { level in
                                Text(level.rawValue.capitalized).tag(level)
                            }
                        }
                        .onChange(of: logLevel) { _, _ in persist() }
                        .accessibilityIdentifier("agentLogLevel-\(pluginID)")

                        // Codex configures OTEL through its own config (it doesn't read
                        // `OTEL_*` env vars like Claude), so the export is opt-out-able
                        // per-agent here (#602). Claude has no equivalent toggle.
                        if pluginID == "codex" {
                            Toggle("Export telemetry (tokens, latency, model)", isOn: $exportTelemetry)
                                .onChange(of: exportTelemetry) { _, _ in persist() }
                                .accessibilityIdentifier("agentExportTelemetry-\(pluginID)")
                                .help(
                                    "Point this agent's OpenTelemetry export at CtrlX's loopback receiver "
                                        + "so the session's token meter, latency, and model show in the UI. "
                                        + "One-way and local only — no prompt or tool content leaves your Mac."
                                )
                        }
                        VStack(alignment: .leading, spacing: 8) {
                            Text("Additional Config Folders").font(.headline)
                            Text("Install the plugin into additional \(agentDisplayName) configuration folders.")
                                .font(.caption).foregroundStyle(.secondary)
                            ForEach(additionalConfigFolders, id: \.self) { folder in
                                configFolderRow(path: folder, removable: true)
                            }
                            Button("Add Folder…") { addConfigFolder() }
                                .accessibilityIdentifier("agentAddFolder-\(pluginID)")
                        }
                        .padding(.top, 8)
                    }
                }
                .settingsAnchor(.agentAdvanced)

                // Remove plugin (only for non-bundled, folder-dropped/URL plugins)
                if !coordinator.isBundledPlugin(id: pluginID) {
                    Section {
                        Button(role: .destructive) {
                            onRemove()
                        } label: {
                            Label("Remove Plugin…", symbol: .minusCircleFill)
                                .foregroundStyle(.red)
                        }
                        .accessibilityIdentifier("removePlugin-\(pluginID)")
                    } footer: {
                        Text("Uninstall the \(agentDisplayName) plugin and delete its files. This cannot be undone.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .formStyle(.grouped)
            .onChange(of: commandDraft) { _, draft in
                if draft == nil {
                    writeError = nil
                }
            }
            .onChange(of: searchRequestID, initial: true) { _, _ in
                if searchSection == .agentAdvanced {
                    advancedExpanded = true
                }
            }
            .disabled(!isLoaded || isApplyingCommand)
            // Load settings whenever the selected plugin changes
            .task(id: pluginID) {
                await loadSettings()
            }
            .onChange(of: coordinator.pluginSettingsRevision) {
                guard isLoaded else { return }
                let committedData = coordinator.pluginSettingsData(id: pluginID)
                if pluginID == CodexPluginCore.pluginID {
                    providers = CodexSettings.decode(from: committedData).providers.map {
                        AgentProviderDraft(profile: $0, pluginID: pluginID)
                    }
                    defaultProviderID = coordinator.enrichedProviderPresentation(id: pluginID).defaultProviderID
                } else if pluginID == ClaudeCodePluginCore.pluginID {
                    providers = ClaudeCodeSettings.decode(from: committedData).providers.map {
                        AgentProviderDraft(profile: $0, pluginID: pluginID)
                    }
                    defaultProviderID = coordinator.enrichedProviderPresentation(id: pluginID).defaultProviderID
                } else if pluginID == AntigravityPluginCore.pluginID {
                    let decoded = AntigravitySettings.decode(from: committedData)
                    providers = decoded.providers.map {
                        AgentProviderDraft(profile: $0, pluginID: pluginID)
                    }
                    nativeAuthentication = decoded.nativeAuthentication
                    hasLegacyAntigravityGeminiKey = coordinator.hasLegacyAntigravityGeminiKey
                    defaultProviderID = coordinator.enrichedProviderPresentation(id: pluginID).defaultProviderID
                }
            }
            .onChange(of: coordinator.agentCLIInstallations?.commandRevision) {
                guard isLoaded, let agent = InstallableAgentCLI(rawValue: pluginID) else { return }
                if commandPath == agent.command {
                    let data = coordinator.pluginSettingsData(id: pluginID)
                    let settings = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
                    commandPath = settings?["command_path"] as? String ?? commandPath
                }
                if case .available = coordinator.agentCLIInstallations?.entries[agent]?.availability {
                    agentUnavailable = false
                    availabilityError = nil
                }
            }
            .sheet(item: $providerEditor) { presentation in
                AgentProviderEditorSheet(
                    presentation: presentation,
                    onSave: { draft in await saveProvider(draft) },
                    onRollback: { original, providerID in
                        await rollbackProvider(original: original, providerID: providerID)
                    },
                    onPartialCommit: { providerID, targetPolicy in
                        await coordinator.markVaultPolicyDesynced(
                            pluginID: pluginID,
                            providerID: providerID,
                            actualKeychainPolicy: targetPolicy
                        )
                    },
                    onCommitted: { mutatedVaultProviderID in
                        if let mutatedVaultProviderID {
                            coordinator.clearVaultPolicyDesync(pluginID: pluginID, providerID: mutatedVaultProviderID)
                        }
                        await coordinator.refreshVaultPolicySyncStatus(republish: false)
                        await coordinator.bumpPluginSettingsAndRepublish()
                    }
                )
            }
            .sheet(isPresented: $showAddManagedAccountSheet) {
                ManagedAccountLoginSheet(
                    pluginID: pluginID,
                    commandPath: commandPath,
                    onAdded: { }
                )
            }
            .sheet(item: $accountToRename) { account in
                VStack(alignment: .leading, spacing: 14) {
                    Text("Rename Subscription Account").font(.headline)
                    Text("The isolated directory \(account.path) stays unchanged so session history is preserved.")
                        .font(.caption).foregroundStyle(.secondary)
                    TextField("Alias", text: $renameAccountDraft)
                        .textFieldStyle(.roundedBorder)
                    HStack {
                        Spacer()
                        Button("Cancel", role: .cancel) { accountToRename = nil }
                        Button("Save") {
                            let targetID = account.id
                            let nextAlias = renameAccountDraft.trimmingCharacters(in: .whitespacesAndNewlines)
                            accountToRename = nil
                            guard !nextAlias.isEmpty else { return }
                            Task {
                                do {
                                    try await coordinator.renameManagedAccount(pluginID: pluginID, id: targetID, newAlias: nextAlias)
                                } catch {
                                    writeError = error.localizedDescription
                                }
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(renameAccountDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }
                .padding(20)
                .frame(width: 380)
            }
            .confirmationDialog("Remove Subscription Account", isPresented: $showRemoveAccountConfirmation, titleVisibility: .visible, presenting: accountToRemove) { account in
                Button("Remove '\(account.alias)' (Keep Files)", role: .destructive) {
                    let targetID = account.id
                    let targetPath = account.path
                    accountToRemove = nil
                    Task {
                        do {
                            try await coordinator.removeManagedAccount(
                                pluginID: pluginID,
                                id: targetID,
                                expectedPath: targetPath,
                                purgeDirectory: false
                            )
                        } catch {
                            writeError = error.localizedDescription
                        }
                    }
                }
                Button("Cancel", role: .cancel) { accountToRemove = nil }
            } message: { account in
                Text("This removes '\(account.alias)' from CtrlX's account list. Its isolated directory (\(account.path)) and session history are kept on disk.")
            }
            .sheet(item: $modelShortcutProvider) { provider in
                AgentProviderModelShortcuts(
                    pluginID: pluginID, provider: provider,
                    defaults: CodexSettings(
                        providers: pluginID == CodexPluginCore.pluginID ? providers.map { $0.codexProfile() } : []
                    ).modelShortcuts(forProviderID: provider.providerID ?? ""),
                    hidden: Binding(get: { modelShortcuts(forProviderID: provider.providerID) }, set: { value in
                        modelShortcutDefaults[provider.providerID ?? ""] = value
                        persist()
                    })
                )
            }
            .confirmationDialog("Delete Provider", isPresented: $showDeleteProviderConfirmation, titleVisibility: .visible, presenting: providerToDelete) { provider in
                Button("Delete \(provider.name)", role: .destructive) {
                    deleteProvider(provider)
                    providerToDelete = nil
                }
                .accessibilityIdentifier("agentConfirmDeleteProvider-\(pluginID)")
                Button("Cancel", role: .cancel) { providerToDelete = nil }
            } message: { provider in
                Text(AgentsSettingsView.deleteProviderConfirmationMessage(
                    providerName: provider.name,
                    pluginID: pluginID,
                    builtInProvider: builtInProvider
                ))
            }
        }

        // MARK: - Computed helpers

        private func applyDefaultProviderSelection(_ newValue: String?) {
            guard isLoaded else { return }
            if ManagedAccountPlugin(rawValue: pluginID) != nil {
                let committed = coordinator.enrichedProviderPresentation(id: pluginID).defaultProviderID
                guard committed != newValue else {
                    defaultProviderID = committed
                    return
                }
                defaultProviderID = newValue
                let targetID = pluginID
                Task {
                    do {
                        try await coordinator.setDefaultProviderSelection(pluginID: targetID, providerID: newValue)
                        writeError = nil
                    } catch {
                        writeError = error.localizedDescription
                        defaultProviderID = coordinator.enrichedProviderPresentation(id: targetID).defaultProviderID
                    }
                }
            } else {
                defaultProviderID = newValue
                persist()
            }
        }

        private func modelShortcuts(forProviderID providerID: String?) -> AgentModelShortcuts {
            switch pluginID {
            case CodexPluginCore.pluginID:
                return CodexSettings(
                    providers: providers.map { $0.codexProfile() },
                    modelShortcutDefaults: modelShortcutDefaults
                ).modelShortcuts(forProviderID: providerID)
            case ClaudeCodePluginCore.pluginID:
                return ClaudeCodeSettings(
                    modelShortcutDefaults: modelShortcutDefaults
                ).modelShortcuts(forProviderID: providerID)
            case AntigravityPluginCore.pluginID:
                return AntigravitySettings(
                    modelShortcutDefaults: modelShortcutDefaults
                ).modelShortcuts(forProviderID: providerID)
            default:
                return modelShortcutDefaults[providerID ?? ""] ?? .init()
            }
        }

        private var managedAccountsSection: some View {
            let accounts = coordinator.managedAccounts(for: pluginID)
            let defaultSlot = coordinator.managedAccountDefaultID(for: pluginID)
            return Section {
                HStack(alignment: .center, spacing: 10) {
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Text("Default")
                            if defaultSlot == AccountRegistry.defaultSlotID {
                                Text("Default")
                                    .font(.caption2.weight(.medium))
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 1)
                                    .background(.tint.opacity(0.14), in: Capsule())
                            }
                        }
                        Text(defaultConfigRoot)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    if defaultSlot != AccountRegistry.defaultSlotID {
                        Button("Set Default") {
                            Task {
                                do {
                                    try await coordinator.setDefaultManagedAccount(pluginID: pluginID, identifier: AccountRegistry.defaultSlotID)
                                    defaultProviderID = builtInProvider?.id
                                } catch {
                                    writeError = error.localizedDescription
                                }
                            }
                        }
                        .buttonStyle(.borderless)
                    }
                }

                ForEach(accounts) { account in
                    HStack(alignment: .center, spacing: 10) {
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 6) {
                                Text(account.alias)
                                if defaultSlot == account.id {
                                    Text("Default")
                                        .font(.caption2.weight(.medium))
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 1)
                                        .background(.tint.opacity(0.14), in: Capsule())
                                }
                            }
                            Text([account.accountHint, account.providerID, account.path].compactMap { $0 }.joined(separator: " · "))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                        Spacer()
                        if defaultSlot != account.id {
                            Button("Set Default") {
                                Task {
                                    do {
                                        try await coordinator.setDefaultManagedAccount(pluginID: pluginID, identifier: account.id)
                                        defaultProviderID = account.providerID
                                    } catch {
                                        writeError = error.localizedDescription
                                    }
                                }
                            }
                            .buttonStyle(.borderless)
                        }
                        Button("Rename") {
                            renameAccountDraft = account.alias
                            accountToRename = account
                        }
                        .buttonStyle(.borderless)
                        Button(role: .destructive) {
                            accountToRemove = account
                            showRemoveAccountConfirmation = true
                        } label: {
                            Symbols.minusCircleFill.image
                        }
                        .buttonStyle(.borderless)
                        .accessibilityLabel("Remove \(account.alias)")
                    }
                }

                Button {
                    showAddManagedAccountSheet = true
                } label: {
                    Label("Add Subscription Account…", symbol: .plusCircleFill)
                }
                .accessibilityIdentifier("agentAddSubscriptionAccount-\(pluginID)")
            } header: {
                Text("Subscription Accounts")
            } footer: {
                Text("Each official subscription account uses its own isolated directory (~/.ctrlx/a/…) and native CLI login without proxying or storing official subscription tokens.")
                    .font(.caption)
            }
        }

        private var providerSettingsSection: some View {
            let subscriptionPrefix = switch pluginID {
            case ClaudeCodePluginCore.pluginID: "Anthropic"
            case AntigravityPluginCore.pluginID: "Google"
            default: "OpenAI"
            }
            let managedOptions = coordinator.managedAccounts(for: pluginID).map { acct in
                AgentProviderOption(
                    id: acct.providerID,
                    name: "\(subscriptionPrefix) · \(acct.alias)",
                    kind: .officialSubscription
                )
            }
            let vaultLegacyGemini = pluginID == AntigravityPluginCore.pluginID
                ? coordinator.vaultProviderMetadata(pluginID: AntigravityPluginCore.pluginID, providerID: AntigravitySettings.legacyGeminiProviderID)
                : nil
            let showLegacyGeminiEntry = pluginID == AntigravityPluginCore.pluginID
                && !providers.contains(where: { $0.providerID == AntigravitySettings.legacyGeminiProviderID })
                && (hasLegacyAntigravityGeminiKey || vaultLegacyGemini != nil || defaultProviderID == AntigravitySettings.legacyGeminiProviderID)
            let defaultProviderEntries = AgentsSettingsView.launchDefaultProviderEntries(
                pluginID: pluginID,
                builtInProvider: builtInProvider,
                managedOptions: managedOptions,
                customProviders: providers.map { ($0.providerID, $0.name) },
                currentDefaultProviderID: defaultProviderID,
                showLegacyGeminiEntry: showLegacyGeminiEntry
            )
            let defaultProviderSelection = Binding<String?>(
                get: {
                    if let defaultProviderID { return defaultProviderID }
                    return builtInProvider?.id
                },
                set: { newValue in
                    applyDefaultProviderSelection(newValue)
                }
            )
            return Section {
                Picker("Launch Default Provider", selection: defaultProviderSelection) {
                    ForEach(defaultProviderEntries) { entry in
                        Text(entry.title).tag(entry.providerID)
                    }
                }
                .accessibilityIdentifier("agentDefaultProvider-\(pluginID)")

                if let builtInProvider, defaultProviderID == nil, let cliName = nativeCLICommandName {
                    HStack(alignment: .firstTextBaseline, spacing: 10) {
                        Text("Not explicitly configured — new sessions follow your native \(cliName) CLI environment.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer(minLength: 8)
                        Button("Use \(builtInProvider.name)") {
                            applyDefaultProviderSelection(builtInProvider.id)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .accessibilityIdentifier("agentUseOfficialDefault-\(pluginID)")
                    }
                }

                if builtInProvider == nil {
                    LabeledContent("Current CLI configuration") {
                        modelShortcutsButton(providerID: nil, name: "Current CLI configuration")
                    }
                }
                if let builtInProvider {
                    LabeledContent("Built in") {
                        HStack {
                            Text(builtInProvider.name)
                            modelShortcutsButton(providerID: builtInProvider.id, name: builtInProvider.name)
                        }
                    }
                }

                if
                    pluginID == AntigravityPluginCore.pluginID
                    && (hasLegacyAntigravityGeminiKey || vaultLegacyGemini != nil)
                    && !providers.contains(where: { $0.providerID == AntigravitySettings.legacyGeminiProviderID }) {
                    let geminiOutOfSync = coordinator.isVaultPolicyOutOfSync(
                        pluginID: AntigravityPluginCore.pluginID,
                        providerID: AntigravitySettings.legacyGeminiProviderID
                    )
                    HStack(alignment: .top, spacing: 12) {
                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: 6) {
                                Text(AntigravitySettings.legacyGeminiProvider.name)
                                if let vaultLegacyGemini {
                                    if geminiOutOfSync {
                                        Label("Vault · Out of Sync", symbol: .exclamationmarkTriangle)
                                            .font(.caption2.weight(.medium))
                                            .foregroundStyle(.orange)
                                            .padding(.horizontal, 6)
                                            .padding(.vertical, 1)
                                            .background(.orange.opacity(0.12), in: Capsule())
                                    } else {
                                        let policy = vaultLegacyGemini.effectiveAccessPolicy
                                        let badgeColor = vaultBadgeColor(for: policy)
                                        Label(policy.badgeTitle, symbol: vaultBadgeSymbol(for: policy))
                                            .font(.caption2.weight(.medium))
                                            .foregroundStyle(badgeColor)
                                            .padding(.horizontal, 6)
                                            .padding(.vertical, 1)
                                            .background(badgeColor.opacity(0.12), in: Capsule())
                                    }
                                } else {
                                    Label("Legacy env (Agent visible)", symbol: .exclamationmarkTriangle)
                                        .font(.caption2.weight(.medium))
                                        .foregroundStyle(.orange)
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 1)
                                        .background(.orange.opacity(0.12), in: Capsule())
                                }
                            }
                            Text(vaultLegacyGemini?.allowedBaseUrl ?? AntigravitySettings.officialGeminiBaseURL)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        if let vaultLegacyGemini, vaultStatus.isAvailable {
                            if geminiOutOfSync {
                                Button(syncingVaultProviderID == AntigravitySettings.legacyGeminiProviderID ? "Syncing…" : "Sync Index") {
                                    syncVaultIndex(providerID: AntigravitySettings.legacyGeminiProviderID)
                                }
                                .buttonStyle(.borderless)
                                .disabled(syncingVaultProviderID != nil)
                            }
                            let switchPlan = coordinator.standaloneVaultSwitchExpectations(for: vaultLegacyGemini)
                            Button(switchingStandaloneGeminiPolicy ? "Switching…" : "Switch to \(switchPlan.targetPolicy.shortLabel)") {
                                switchStandaloneGeminiPolicy(metadata: vaultLegacyGemini, plan: switchPlan)
                            }
                            .buttonStyle(.borderless)
                            .disabled(switchingStandaloneGeminiPolicy || migratingProviderID != nil)
                        } else if vaultLegacyGemini == nil && vaultStatus.isAvailable {
                            Button(migratingProviderID == AntigravitySettings.legacyGeminiProviderID ? "Migrating…" : "Migrate to Vault") {
                                migrateLegacyAntigravityGemini()
                            }
                            .buttonStyle(.borderless)
                            .disabled(migratingProviderID != nil)
                        }
                        if hasLegacyAntigravityGeminiKey {
                            Button(role: .destructive) {
                                Task { await removeLegacyAntigravityGeminiKey() }
                            } label: {
                                Symbols.minusCircleFill.image
                            }
                            .buttonStyle(.borderless)
                            .accessibilityLabel("Remove legacy Gemini API key")
                        }
                    }
                }

                ForEach(providers) { provider in
                    let isVault = isVaultBacked(provider)
                    let isLoopback = VaultLaunchSpec.isLoopbackBaseURL(provider.baseURL)
                    let vaultMeta = isVault ? coordinator.vaultProviderMetadata(pluginID: pluginID, providerID: provider.providerID) : nil
                    let isOutOfSync = isVault && (coordinator.isVaultPolicyOutOfSync(pluginID: pluginID, providerID: provider.providerID) || vaultMeta == nil)
                    HStack(alignment: .top, spacing: 12) {
                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: 6) {
                                Text(provider.name.isEmpty ? "Unnamed Provider" : provider.name)
                                if isVault {
                                    if isOutOfSync {
                                        Label("Vault · Out of Sync", symbol: .exclamationmarkTriangle)
                                            .font(.caption2.weight(.medium))
                                            .foregroundStyle(.orange)
                                            .padding(.horizontal, 6)
                                            .padding(.vertical, 1)
                                            .background(.orange.opacity(0.12), in: Capsule())
                                    } else {
                                        let policy = vaultPolicy(for: provider.providerID)
                                        let badgeColor = vaultBadgeColor(for: policy)
                                        Label(policy.badgeTitle, symbol: vaultBadgeSymbol(for: policy))
                                            .font(.caption2.weight(.medium))
                                            .foregroundStyle(badgeColor)
                                            .padding(.horizontal, 6)
                                            .padding(.vertical, 1)
                                            .background(badgeColor.opacity(0.12), in: Capsule())
                                    }
                                } else if isLoopback {
                                    Text("Local HTTP")
                                        .font(.caption2.weight(.medium))
                                        .foregroundStyle(.secondary)
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 1)
                                        .background(.secondary.opacity(0.14), in: Capsule())
                                } else {
                                    Label("Legacy env (Agent visible)", symbol: .exclamationmarkTriangle)
                                        .font(.caption2.weight(.medium))
                                        .foregroundStyle(.orange)
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 1)
                                        .background(.orange.opacity(0.12), in: Capsule())
                                }
                            }
                            Text(provider.baseURL)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            if !providerSummary(provider).isEmpty {
                                Text(providerSummary(provider))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                        }
                        Spacer()
                        if isOutOfSync && vaultStatus.isAvailable {
                            Button(syncingVaultProviderID == provider.providerID ? "Syncing…" : "Sync Index") {
                                syncVaultIndex(providerID: provider.providerID)
                            }
                            .buttonStyle(.borderless)
                            .disabled(syncingVaultProviderID != nil)
                        }
                        if !isVault && !isLoopback && vaultStatus.isAvailable && ManagedAccountPlugin(rawValue: pluginID) != nil {
                            Button(migratingProviderID == provider.providerID ? "Migrating…" : "Migrate to Vault") {
                                migrateProvider(provider)
                            }
                            .buttonStyle(.borderless)
                            .disabled(migratingProviderID != nil)
                        }
                        modelShortcutsButton(providerID: provider.providerID, name: provider.name)
                        Button("Edit") {
                            providerEditor = AgentProviderEditorPresentation(
                                pluginID: pluginID,
                                original: provider,
                                providers: providerOptions
                            )
                        }
                        .buttonStyle(.borderless)
                        Button(role: .destructive) {
                            providerToDelete = provider
                            showDeleteProviderConfirmation = true
                        } label: {
                            Symbols.minusCircleFill.image
                        }
                        .buttonStyle(.borderless)
                        .accessibilityLabel("Delete \(provider.name)")
                    }
                }

                Button("Add Provider…") {
                    providerEditor = AgentProviderEditorPresentation(
                        pluginID: pluginID,
                        original: nil,
                        providers: providerOptions
                    )
                }
                .accessibilityIdentifier("agentAddProvider-\(pluginID)")
            } header: {
                Text("Providers")
            } footer: {
                Text("The launch default applies when no Provider is selected. New Agent and Fork can choose a Provider for that launch.")
                if case let .unavailable(reason) = vaultStatus, ManagedAccountPlugin(rawValue: pluginID) != nil {
                    Text("CtrlXVault unavailable on this build: \(reason.message)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    Text("HTTPS API keys are protected by CtrlXVault (Data Protection Keychain) and injected via a loopback placeholder proxy so Agents never see the real key. Choose Remote (default) for unattended / Remote Viewer launches or Touch ID for per-launch confirmation.")
                        .font(.caption)
                }
            }
            .settingsAnchor(.agentProviders)
        }

        private func isVaultBacked(_ provider: AgentProviderDraft) -> Bool {
            provider.storageMode == VaultProviderStorageMode.vaultDataProtection.rawValue
                || coordinator.vaultProviderMetadata(pluginID: pluginID, providerID: provider.providerID) != nil
        }

        private func vaultPolicy(for providerID: String) -> VaultAccessPolicy {
            coordinator.vaultProviderMetadata(pluginID: pluginID, providerID: providerID)?.effectiveAccessPolicy ?? .touchID
        }

        private func vaultBadgeSymbol(for policy: VaultAccessPolicy) -> Symbols {
            policy == .touchID ? .lockFill : .shield
        }

        private func vaultBadgeColor(for policy: VaultAccessPolicy) -> Color {
            policy == .touchID ? .green : .blue
        }

        private func syncVaultIndex(providerID: String) {
            guard syncingVaultProviderID == nil else { return }
            syncingVaultProviderID = providerID
            writeError = nil
            Task {
                defer { syncingVaultProviderID = nil }
                do {
                    try await coordinator.syncVaultPolicyIndex(pluginID: pluginID, providerID: providerID)
                } catch {
                    writeError = error.localizedDescription
                }
            }
        }

        private func switchStandaloneGeminiPolicy(
            metadata: VaultProviderMetadata,
            plan: AppCoordinator.StandaloneVaultSwitchExpectations
        ) {
            guard !switchingStandaloneGeminiPolicy else { return }
            switchingStandaloneGeminiPolicy = true
            writeError = nil
            Task {
                defer { switchingStandaloneGeminiPolicy = false }
                do {
                    _ = try await coordinator.switchVaultProviderPolicy(
                        pluginID: AntigravityPluginCore.pluginID,
                        providerID: AntigravitySettings.legacyGeminiProviderID,
                        targetPolicy: plan.targetPolicy,
                        expectedRevision: plan.expectedRevision,
                        expectedKeychainRevision: plan.expectedKeychainRevision,
                        expectedCurrentPolicy: plan.expectedCurrentPolicy,
                        expectedBaseURL: metadata.allowedBaseUrl,
                        expectedAuthHeader: metadata.authHeader
                    )
                } catch {
                    writeError = error.localizedDescription
                }
            }
        }

        private func migrateLegacyAntigravityGemini() {
            guard migratingProviderID == nil else { return }
            let targetID = AntigravitySettings.legacyGeminiProviderID
            migratingProviderID = targetID
            writeError = nil
            Task {
                defer { migratingProviderID = nil }
                do {
                    try await coordinator.migrateLegacyProviderToVault(
                        pluginID: AntigravityPluginCore.pluginID,
                        providerID: targetID,
                        baseURL: AntigravitySettings.officialGeminiBaseURL,
                        authHeader: .xGoogAPIKey,
                        deleteLegacy: false
                    )
                    let committed = AntigravitySettings.decode(from: coordinator.pluginSettingsData(id: AntigravityPluginCore.pluginID))
                    providers = committed.providers.map { AgentProviderDraft(profile: $0, pluginID: AntigravityPluginCore.pluginID) }
                    defaultProviderID = coordinator.enrichedProviderPresentation(id: AntigravityPluginCore.pluginID).defaultProviderID
                } catch {
                    writeError = error.localizedDescription
                }
            }
        }

        private func removeLegacyAntigravityGeminiKey() async {
            writeError = nil
            do {
                try await coordinator.removeLegacyAntigravityGeminiKey()
                hasLegacyAntigravityGeminiKey = coordinator.hasLegacyAntigravityGeminiKey
                defaultProviderID = coordinator.enrichedProviderPresentation(id: AntigravityPluginCore.pluginID).defaultProviderID
            } catch {
                hasLegacyAntigravityGeminiKey = coordinator.hasLegacyAntigravityGeminiKey
                defaultProviderID = coordinator.enrichedProviderPresentation(id: AntigravityPluginCore.pluginID).defaultProviderID
                writeError = error.localizedDescription
            }
        }

        private func migrateProvider(_ provider: AgentProviderDraft) {
            guard migratingProviderID == nil else { return }
            migratingProviderID = provider.providerID
            writeError = nil
            let authHeader: VaultAuthHeader = switch pluginID {
            case ClaudeCodePluginCore.pluginID:
                provider.authKind == .authToken ? .anthropicAuthToken : .xAPIKey
            case AntigravityPluginCore.pluginID:
                .xGoogAPIKey
            default:
                .authorizationBearer
            }
            Task {
                defer { migratingProviderID = nil }
                do {
                    try await coordinator.migrateLegacyProviderToVault(
                        pluginID: pluginID,
                        providerID: provider.providerID,
                        baseURL: provider.baseURL,
                        authHeader: authHeader,
                        deleteLegacy: false
                    )
                    if let idx = providers.firstIndex(where: { $0.providerID == provider.providerID }) {
                        providers[idx].storageMode = VaultProviderStorageMode.vaultDataProtection.rawValue
                    }
                } catch {
                    writeError = error.localizedDescription
                }
            }
        }

        private var nativeCLICommandName: String? {
            switch pluginID {
            case CodexPluginCore.pluginID: "codex"
            case ClaudeCodePluginCore.pluginID: "claude"
            case AntigravityPluginCore.pluginID: "agy"
            default: nil
            }
        }

        private var builtInProvider: AgentProviderOption? {
            switch pluginID {
            case "codex": CodexSettings.builtInProvider
            case "claude-code": ClaudeCodeSettings.builtInProvider
            case "antigravity": AntigravitySettings.builtInProvider
            default: nil
            }
        }

        private var providerOptions: [AgentProviderOption] {
            [builtInProvider].compactMap { $0 }
                + providers.map { AgentProviderOption(id: $0.providerID, name: $0.name) }
        }

        private func modelShortcutsButton(providerID: String?, name: String) -> some View {
            Button("Model Shortcuts…") {
                modelShortcutProvider = .init(providerID: providerID, name: name)
            }
            .buttonStyle(.borderless)
            .accessibilityLabel("Default model shortcuts for \(name)")
        }

        private func providerSummary(_ provider: AgentProviderDraft) -> String {
            let effort = pluginID == ClaudeCodePluginCore.pluginID
                ? provider.claudeReasoningEffort?.displayName
                : (pluginID == AntigravityPluginCore.pluginID ? nil : provider.reasoningEffort?.displayName)
            let contextWindow = pluginID == ClaudeCodePluginCore.pluginID
                ? provider.contextWindowTokens.map { "\($0) tokens" }
                : nil
            let customModelsTag = (pluginID == AntigravityPluginCore.pluginID && provider.customModelsEnabled)
                ? "customModelsConfig"
                : nil
            return [provider.model, provider.modelIDs.count > 1 ? "\(provider.modelIDs.count) models" : nil, effort, contextWindow, customModelsTag]
                .compactMap { value in
                    guard let value, !value.isEmpty else { return nil }
                    return value
                }
                .joined(separator: " · ")
        }

        private func saveProvider(_ draft: AgentProviderDraft) async -> String? {
            let previous = providers
            if let index = providers.firstIndex(where: { $0.providerID == draft.providerID }) {
                providers[index] = draft
            } else {
                providers.append(draft)
            }
            let id = pluginID
            let snapshot = formSnapshot()
            let error = await coordinator.updatePluginSettings(id: id) { committedData in
                PluginAgentSettingsPersistence.encode(
                    pluginID: id,
                    form: snapshot,
                    committedSettingsData: committedData,
                    providerMutation: .upsert(draft)
                )
            }
            if let error {
                providers = previous
                writeError = error
                return error
            }
            writeError = nil
            return nil
        }

        private func rollbackProvider(original: AgentProviderDraft?, providerID: String) async {
            let mutation: PluginAgentSettingsPersistence.ProviderMutation
            if let original {
                if let index = providers.firstIndex(where: { $0.providerID == providerID }) {
                    providers[index] = original
                } else {
                    providers.append(original)
                }
                mutation = .upsert(original)
            } else {
                providers.removeAll { $0.providerID == providerID }
                mutation = .remove(providerID)
            }
            let id = pluginID
            let snapshot = formSnapshot()
            _ = await coordinator.updatePluginSettings(id: id) { committedData in
                PluginAgentSettingsPersistence.encode(
                    pluginID: id,
                    form: snapshot,
                    committedSettingsData: committedData,
                    providerMutation: mutation
                )
            }
        }

        private func deleteProvider(_ provider: AgentProviderDraft) {
            let wasVault = isVaultBacked(provider)
            let targetPluginID = pluginID
            let targetProviderID = provider.providerID
            let targetName = provider.name
            let previousProviders = providers
            let previousShortcuts = modelShortcutDefaults
            let previousDefault = defaultProviderID
            var capturedCommittedDefault: String?
            var capturedRollbackTarget = provider
            @Dependency(VaultHelperClient.self) var vaultHelper
            writeError = nil
            Task {
                let error = await AgentProviderDeleteWorkflow.commit(
                    pluginID: targetPluginID,
                    providerID: targetProviderID,
                    providerName: targetName,
                    wasVaultManaged: wasVault,
                    secrets: secrets,
                    vaultHelper: vaultHelper,
                    persistRemoval: {
                        providers.removeAll { $0.providerID == targetProviderID }
                        modelShortcutDefaults.removeValue(forKey: targetProviderID)
                        let formWasDefault = (defaultProviderID == targetProviderID)
                        if formWasDefault {
                            defaultProviderID = nil
                        }
                        let snapshot = formSnapshot()
                        if
                            let persistError = await coordinator.updatePluginSettings(id: targetPluginID, transform: { committedData in
                                let latestDefault = targetPluginID == AntigravityPluginCore.pluginID
                                    ? AntigravitySettings.decode(from: committedData).effectiveSettingsDefaultProviderID()
                                    : PluginAgentSettingsPersistence.committedDefaultProviderID(
                                        pluginID: targetPluginID,
                                        settingsData: committedData
                                    )
                                capturedCommittedDefault = latestDefault
                                capturedRollbackTarget = PluginAgentSettingsPersistence.committedProviderDraft(
                                    pluginID: targetPluginID,
                                    providerID: targetProviderID,
                                    settingsData: committedData
                                ) ?? provider
                                let clearDefault = (latestDefault == targetProviderID)
                                return PluginAgentSettingsPersistence.encode(
                                    pluginID: targetPluginID,
                                    form: snapshot,
                                    committedSettingsData: committedData,
                                    explicitDefaultOverride: clearDefault ? .some(nil) : nil,
                                    providerMutation: .remove(targetProviderID)
                                )
                            }) {
                            providers = previousProviders
                            modelShortcutDefaults = previousShortcuts
                            defaultProviderID = previousDefault
                            return persistError
                        }
                        return nil
                    },
                    rollbackRemoval: {
                        providers = previousProviders
                        modelShortcutDefaults = previousShortcuts
                        defaultProviderID = previousDefault
                        let restoredDefault: String?? = (capturedCommittedDefault == targetProviderID) ? .some(capturedCommittedDefault) : nil
                        let rollbackTarget = capturedRollbackTarget
                        let snapshot = formSnapshot()
                        _ = await coordinator.updatePluginSettings(id: targetPluginID) { committedData in
                            PluginAgentSettingsPersistence.encode(
                                pluginID: targetPluginID,
                                form: snapshot,
                                committedSettingsData: committedData,
                                explicitDefaultOverride: restoredDefault,
                                providerMutation: .upsert(rollbackTarget)
                            )
                        }
                    }
                )
                if
                    targetPluginID == AntigravityPluginCore.pluginID,
                    targetProviderID == AntigravitySettings.legacyGeminiProviderID {
                    await coordinator.refreshLegacyAntigravityGeminiKeyState(republish: false)
                }
                if error == nil {
                    await coordinator.bumpPluginSettingsAndRepublish()
                }
                guard pluginID == targetPluginID else { return }
                writeError = error
                if targetPluginID == AntigravityPluginCore.pluginID {
                    hasLegacyAntigravityGeminiKey = coordinator.hasLegacyAntigravityGeminiKey
                }
            }
        }

        @ViewBuilder
        private func configFolderRow(path: String, removable: Bool) -> some View {
            let remove: (() -> Void)? = removable ? {
                additionalConfigFolders.removeAll { $0 == path }
                persist()
            } : nil
            if ["codex", "claude-code", "traex", "antigravity"].contains(pluginID), let installations = coordinator.agentPluginInstallations {
                BundledAgentPluginRow(
                    installations: installations,
                    location: AgentPluginLocation(pluginID: pluginID, configRoot: removable ? path : nil),
                    folderPath: path, agentName: agentDisplayName, onRemove: remove
                )
                .id(coordinator.agentCLIInstallations?.commandRevision ?? 0)
            } else {
                AgentConfigFolderRow(pluginID: pluginID, folderPath: path, isRemovable: removable, onRemove: remove)
            }
        }

        private var agentDisplayName: String {
            coordinator.agentPluginList().first { $0.id == pluginID }?.name ?? pluginID
        }

        @ViewBuilder
        private func updateStatusRow(_ updateManager: PluginUpdateManager) -> some View {
            switch updateManager.inlineStatus[pluginID] {
            case .upToDate:
                Text("Up to date")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("agentUpdateStatus-\(pluginID)")
            case let .updated(version, needsAppRestart):
                Text(
                    needsAppRestart
                        ? "Updated to \(version) — restart CtrlX and your \(agentDisplayName) sessions"
                        : "Updated to \(version)"
                )
                .font(.caption)
                .foregroundStyle(.orange)
                .accessibilityIdentifier("agentUpdateStatus-\(pluginID)")
            case let .updateAvailableNewSource(version):
                HStack(spacing: 8) {
                    Label(
                        "Update \(version) is served from a new source",
                        symbol: .exclamationmarkTriangle
                    )
                    .font(.caption)
                    .foregroundStyle(.orange)
                    Button("Review…") {
                        if let url = updateManager.manifestURL(pluginID) {
                            onReviewUpdate(url)
                        }
                    }
                    .accessibilityIdentifier("agentReviewUpdate-\(pluginID)")
                }
                .accessibilityIdentifier("agentUpdateStatus-\(pluginID)")
            case let .failed(message):
                Text(message)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .accessibilityIdentifier("agentUpdateStatus-\(pluginID)")
            case .checking,
                 nil:
                EmptyView()
            }
        }

        /// Help text for the Apple-Intelligence completion-check toggle. Built
        /// here (not inline) so the `Form` body stays within the type-checker's
        /// reach.
        private var detectFalseStopsHelp: String {
            "When \(agentDisplayName) stops while a background task or cron is still "
                + "pending, use on-device Apple Intelligence to check whether the last "
                + "message really reads as finished. If it doesn't, the session stays "
                + "marked as working and the summary arrives as a \"Still Working\" "
                + "notification instead of a done one. Runs entirely on your Mac. "
                + "Requires Apple Intelligence (macOS 26+); otherwise ignored."
        }

        private var defaultConfigRoot: String {
            switch pluginID {
            case "claude-code": return "~/.claude"
            case "codex": return "~/.codex"
            case "traex": return "~/.trae"
            // A sidecar declares its own default root in the manifest
            // (`sidecar.default_config_root`); fall back to `~` when absent.
            default: return coordinator.pluginDefaultConfigRoot(id: pluginID) ?? "~"
            }
        }

        // MARK: - Load

        @MainActor
        private func loadSettings() async {
            isLoaded = false
            writeError = nil

            let data = coordinator.pluginSettingsData(id: pluginID)
            switch pluginID {
            case "claude-code":
                let s = ClaudeCodeSettings.decode(from: data)
                commandPath = s.commandPath
                autoRun = s.autoRun
                logLevel = s.logLevel
                closePaneOnSessionEnd = s.closePaneOnSessionEnd
                additionalConfigFolders = s.additionalConfigFolders
                exportTelemetry = true
                detectFalseStops = s.detectFalseStops
                providers = s.providers.map { AgentProviderDraft(profile: $0, pluginID: pluginID) }
                defaultProviderID = coordinator.enrichedProviderPresentation(id: pluginID).defaultProviderID
                modelShortcutDefaults = s.modelShortcutDefaults
                detectFalseStopsAvailability = stopFinalityClassifier.availability()
                vaultStatus = await coordinator.vaultCapabilityStatus()
                await coordinator.refreshVaultPolicySyncStatus(republish: false)
            case "codex",
                 "traex":
                let s = (pluginID == "traex" ? CodexDistribution.traex : .codex).settings(from: data)
                commandPath = s.commandPath
                autoRun = s.autoRun
                logLevel = s.logLevel
                closePaneOnSessionEnd = s.closePaneOnSessionEnd
                additionalConfigFolders = s.additionalConfigFolders
                exportTelemetry = s.exportTelemetry
                detectFalseStops = true
                providers = s.providers.map { AgentProviderDraft(profile: $0, pluginID: pluginID) }
                if pluginID == CodexPluginCore.pluginID {
                    defaultProviderID = coordinator.enrichedProviderPresentation(id: pluginID).defaultProviderID
                    vaultStatus = await coordinator.vaultCapabilityStatus()
                    await coordinator.refreshVaultPolicySyncStatus(republish: false)
                } else {
                    defaultProviderID = s.resolvedDefaultProviderID(managedAccounts: [])
                }
                modelShortcutDefaults = s.modelShortcutDefaults
            case "antigravity":
                let s = AntigravitySettings.decode(from: data)
                commandPath = s.commandPath
                autoRun = s.autoRun
                logLevel = s.logLevel
                closePaneOnSessionEnd = s.closePaneOnSessionEnd
                additionalConfigFolders = s.additionalConfigFolders
                nativeMode = s.nativeMode
                nativeAgent = s.nativeAgent
                nativeAuthentication = s.nativeAuthentication
                exportTelemetry = true
                detectFalseStops = true
                providers = s.providers.map { AgentProviderDraft(profile: $0, pluginID: pluginID) }
                modelShortcutDefaults = s.modelShortcutDefaults
                vaultStatus = await coordinator.vaultCapabilityStatus()
                await coordinator.refreshLegacyAntigravityGeminiKeyState()
                await coordinator.refreshVaultPolicySyncStatus(republish: false)
                hasLegacyAntigravityGeminiKey = coordinator.hasLegacyAntigravityGeminiKey
                defaultProviderID = coordinator.enrichedProviderPresentation(id: pluginID).defaultProviderID
            default:
                // Any non-bundled sidecar: generic settings that persist + reach
                // the sidecar via apply_settings.
                let s = SidecarPluginSettings.decode(from: data)
                nativeMode = s.nativeMode
                nativeAgent = s.nativeAgent
                nativeAuthentication = s.nativeAuthentication == "cli" ? "" : s.nativeAuthentication
                commandPath = s.commandPath
                autoRun = s.autoRun
                logLevel = s.logLevel
                closePaneOnSessionEnd = s.closePaneOnSessionEnd
                additionalConfigFolders = s.additionalConfigFolders
                exportTelemetry = true
                detectFalseStops = true
                providers = []
                defaultProviderID = nil
                modelShortcutDefaults = [:]
            }

            // Check agent availability for the default root
            let loadedCommand = commandPath
            let status = await coordinator.pluginInstallStatus(id: pluginID, configRoot: nil)
            agentUnavailable = (status == .agentUnavailable)
            if case let .checkFailed(message) = status {
                availabilityError = message
            } else {
                availabilityError = nil
            }
            // CLI setup may finish while the plugin check is suspended. Preserve typed drafts,
            // but don't let the next toggle save the pre-install command back over the new path.
            if let agent = InstallableAgentCLI(rawValue: pluginID), commandPath == loadedCommand {
                commandPath = AgentCLICommandSettings.command(in: coordinator.pluginSettingsData(id: pluginID), agent: agent)
                if case let .available(path, _, _) = coordinator.agentCLIInstallations?.entries[agent]?.availability, path == commandPath {
                    agentUnavailable = false
                }
            }

            isLoaded = true
        }

        // MARK: - Persist

        private func persist() {
            guard isLoaded else { return }
            let id = pluginID
            let snapshot = formSnapshot()
            Task {
                let error = await coordinator.updatePluginSettings(id: id) { committedData in
                    PluginAgentSettingsPersistence.encode(
                        pluginID: id,
                        form: snapshot,
                        committedSettingsData: committedData
                    )
                }
                guard pluginID == id else { return }
                writeError = error
            }
        }

        private func formSnapshot(commandPath: String? = nil) -> PluginAgentSettingsPersistence.FormSnapshot {
            .init(
                commandPath: commandPath ?? self.commandPath,
                autoRun: autoRun,
                logLevel: logLevel,
                additionalConfigFolders: additionalConfigFolders,
                closePaneOnSessionEnd: closePaneOnSessionEnd,
                exportTelemetry: exportTelemetry,
                detectFalseStops: detectFalseStops,
                nativeMode: nativeMode,
                nativeAgent: nativeAgent,
                nativeAuthentication: nativeAuthentication,
                formDefaultProviderID: defaultProviderID,
                modelShortcutDefaults: modelShortcutDefaults
            )
        }

        // MARK: - Browse

        private func applyCommand() async {
            guard isLoaded, !isApplyingCommand, let draft = commandDraft, draft != commandPath else { return }
            isApplyingCommand = true
            writeError = nil
            defer { isApplyingCommand = false }
            do {
                let path = try await SettingsCommandValidation.resolve(draft, preserveCommandName: true)
                let id = pluginID
                let snapshot = formSnapshot(commandPath: path)
                if
                    let error = await coordinator.updatePluginSettings(id: id, transform: { committedData in
                        PluginAgentSettingsPersistence.encode(
                            pluginID: id,
                            form: snapshot,
                            committedSettingsData: committedData
                        )
                    }) {
                    writeError = error
                    return
                }
                commandPath = path
                commandDraft = nil
                commandApplied = true
                agentUnavailable = false
                availabilityError = nil
            } catch {
                writeError = error.localizedDescription
            }
        }

        @MainActor
        private func browseForCommand() {
            let panel = NSOpenPanel()
            panel.canChooseFiles = true
            panel.canChooseDirectories = false
            panel.allowsMultipleSelection = false
            let path = commandDraft ?? commandPath
            panel.directoryURL = path.hasPrefix("/")
                ? URL(fileURLWithPath: path).deletingLastPathComponent()
                : URL(fileURLWithPath: "/opt/homebrew/bin")
            panel.message = "Select the \(agentDisplayName) executable"

            if panel.runModal() == .OK, let url = panel.url {
                commandDraft = url.path
                commandApplied = false
            }
        }

        @MainActor
        private func addConfigFolder() {
            let panel = NSOpenPanel()
            panel.canChooseFiles = false
            panel.canChooseDirectories = true
            panel.allowsMultipleSelection = false
            panel.showsHiddenFiles = FileOpeningPreferences.currentShowHiddenFilesByDefault()
            panel.directoryURL = FileManager.default.homeDirectoryForCurrentUser
            panel.message = "Select an additional config folder for \(agentDisplayName)"
            panel.prompt = "Add Folder"

            guard panel.runModal() == .OK, let url = panel.url else { return }
            let path = url.standardizedFileURL.path
            guard !additionalConfigFolders.contains(path) else { return }
            additionalConfigFolders.append(path)
            persist()
        }
    }

    // MARK: - Provider editing

    struct AgentProviderDraft: Identifiable, Equatable {
        let providerID: String
        var name: String
        var baseURL: String
        var model: String
        var models: [String]?
        var modelIDs: [String] {
            AgentProviderModels.ids(defaultModel: model, models: models)
        }

        var environmentKey: String
        var authKind: ClaudeProviderAuthKind
        var reasoningEffort: CodexReasoningEffort?
        var claudeReasoningEffort: ClaudeReasoningEffort?
        var contextWindowTokens: Int?
        var storageMode: String?
        var customModelsEnabled: Bool

        var id: String {
            providerID
        }

        init(pluginID: String) {
            self.providerID = UUID().uuidString.lowercased()
            self.name = ""
            self.baseURL = ""
            self.model = ""
            self.reasoningEffort = nil
            self.claudeReasoningEffort = nil
            self.contextWindowTokens = nil
            self.storageMode = nil
            self.customModelsEnabled = false
            switch pluginID {
            case ClaudeCodePluginCore.pluginID:
                self.environmentKey = ClaudeProviderAuthKind.authToken.environmentKey
                self.authKind = .authToken
            case AntigravityPluginCore.pluginID:
                self.environmentKey = "GEMINI_API_KEY"
                self.authKind = .apiKey
            default:
                self.environmentKey = "OPENAI_API_KEY"
                self.authKind = .apiKey
            }
        }

        init(profile: CodexProviderProfile, pluginID _: String) {
            self.providerID = profile.id
            self.name = profile.name
            self.baseURL = profile.baseURL
            self.model = profile.model
            self.models = profile.models
            self.environmentKey = profile.environmentKey
            self.authKind = .apiKey
            self.reasoningEffort = profile.reasoningEffort
            self.claudeReasoningEffort = nil
            self.contextWindowTokens = nil
            self.storageMode = profile.storageMode
            self.customModelsEnabled = false
        }

        init(profile: ClaudeProviderProfile, pluginID _: String) {
            self.providerID = profile.id
            self.name = profile.name
            self.baseURL = profile.baseURL
            self.model = profile.model
            self.models = profile.models
            self.environmentKey = profile.environmentKey
            self.authKind = profile.authKind
            self.reasoningEffort = nil
            self.claudeReasoningEffort = profile.reasoningEffort
            self.contextWindowTokens = profile.contextWindowTokens
            self.storageMode = profile.storageMode
            self.customModelsEnabled = false
        }

        init(profile: AntigravityProviderProfile, pluginID _: String) {
            self.providerID = profile.id
            self.name = profile.name
            self.baseURL = profile.baseURL
            self.model = profile.model
            self.models = profile.models
            self.environmentKey = profile.environmentKey
            self.authKind = .apiKey
            self.reasoningEffort = nil
            self.claudeReasoningEffort = nil
            self.contextWindowTokens = nil
            self.storageMode = profile.storageMode
            self.customModelsEnabled = profile.customModelsEnabled ?? false
        }

        func codexProfile() -> CodexProviderProfile {
            CodexProviderProfile(
                id: providerID,
                name: name,
                baseURL: baseURL,
                model: model,
                models: models,
                environmentKey: environmentKey,
                reasoningEffort: reasoningEffort,
                storageMode: storageMode
            )
        }

        func claudeProfile() -> ClaudeProviderProfile {
            ClaudeProviderProfile(
                id: providerID,
                name: name,
                baseURL: baseURL,
                model: model,
                models: models,
                authKind: authKind,
                environmentKey: authKind.environmentKey,
                reasoningEffort: claudeReasoningEffort,
                contextWindowTokens: contextWindowTokens,
                storageMode: storageMode
            )
        }

        func antigravityProfile() -> AntigravityProviderProfile {
            AntigravityProviderProfile(
                id: providerID,
                name: name,
                baseURL: baseURL,
                model: model,
                models: models,
                environmentKey: "GEMINI_API_KEY",
                reasoningEffort: nil,
                storageMode: storageMode,
                customModelsEnabled: customModelsEnabled ? true : nil
            )
        }
    }

    struct AgentProviderEditorPresentation: Identifiable {
        let id = UUID()
        let pluginID: String
        let original: AgentProviderDraft?
        let providers: [AgentProviderOption]

        func nameValidationError(for draft: AgentProviderDraft) -> String? {
            let name = draft.name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty else { return "Enter a Provider name." }
            // Existing duplicate names must not block connection-only edits.
            if let original, name.caseInsensitiveCompare(original.name.trimmingCharacters(in: .whitespacesAndNewlines)) == .orderedSame {
                return nil
            }
            if
                providers.contains(where: {
                    $0.id != draft.providerID
                        && name.caseInsensitiveCompare($0.name.trimmingCharacters(in: .whitespacesAndNewlines)) == .orderedSame
                }) {
                return "A Provider with this name already exists. Choose a different name."
            }
            return nil
        }
    }

    /// Shared persistence helper ensuring ordinary form edits (such as toggling
    /// `closePaneOnSessionEnd` while Settings stays open) never overwrite a
    /// `default_provider_id` (`R05c`) or migrated Provider `storage_mode` (`R59`)
    /// committed externally by CLI.
    enum PluginAgentSettingsPersistence {
        enum ProviderMutation: Equatable {
            case upsert(AgentProviderDraft)
            case remove(String)
        }

        static func committedDefaultProviderID(pluginID: String, settingsData: Data) -> String? {
            switch pluginID {
            case ClaudeCodePluginCore.pluginID:
                ClaudeCodeSettings.decode(from: settingsData).defaultProviderID
            case CodexPluginCore.pluginID:
                CodexSettings.decode(from: settingsData).defaultProviderID
            case "traex":
                CodexDistribution.traex.settings(from: settingsData).defaultProviderID
            case AntigravityPluginCore.pluginID:
                AntigravitySettings.decode(from: settingsData).defaultProviderID
            default:
                nil
            }
        }

        static func committedProviderDraft(
            pluginID: String,
            providerID: String,
            settingsData: Data
        ) -> AgentProviderDraft? {
            switch pluginID {
            case ClaudeCodePluginCore.pluginID:
                ClaudeCodeSettings.decode(from: settingsData).providers
                    .first(where: { $0.id == providerID })
                    .map { AgentProviderDraft(profile: $0, pluginID: pluginID) }
            case CodexPluginCore.pluginID:
                CodexSettings.decode(from: settingsData).providers
                    .first(where: { $0.id == providerID })
                    .map { AgentProviderDraft(profile: $0, pluginID: pluginID) }
            case "traex":
                CodexDistribution.traex.settings(from: settingsData).providers
                    .first(where: { $0.id == providerID })
                    .map { AgentProviderDraft(profile: $0, pluginID: pluginID) }
            case AntigravityPluginCore.pluginID:
                AntigravitySettings.decode(from: settingsData).providers
                    .first(where: { $0.id == providerID })
                    .map { AgentProviderDraft(profile: $0, pluginID: pluginID) }
            default:
                nil
            }
        }

        /// Ordinary form edits (`mutation == nil`) preserve the latest
        /// committed disk `providers` verbatim (`R59`); explicit provider edits
        /// merge ONLY the target `providerID` against committed disk state.
        static func resolvedCodexProviders(
            pluginID: String,
            committedSettingsData: Data,
            mutation: ProviderMutation? = nil
        ) -> [CodexProviderProfile] {
            var list = (pluginID == "traex" ? CodexDistribution.traex : .codex)
                .settings(from: committedSettingsData)
                .providers
            switch mutation {
            case nil:
                return list
            case let .upsert(draft):
                let profile = draft.codexProfile()
                if let idx = list.firstIndex(where: { $0.id == profile.id }) {
                    list[idx] = profile
                } else {
                    list.append(profile)
                }
                return list
            case let .remove(providerID):
                list.removeAll { $0.id == providerID }
                return list
            }
        }

        static func resolvedClaudeProviders(
            committedSettingsData: Data,
            mutation: ProviderMutation? = nil
        ) -> [ClaudeProviderProfile] {
            var list = ClaudeCodeSettings.decode(from: committedSettingsData).providers
            switch mutation {
            case nil:
                return list
            case let .upsert(draft):
                let profile = draft.claudeProfile()
                if let idx = list.firstIndex(where: { $0.id == profile.id }) {
                    list[idx] = profile
                } else {
                    list.append(profile)
                }
                return list
            case let .remove(providerID):
                list.removeAll { $0.id == providerID }
                return list
            }
        }

        static func resolvedAntigravityProviders(
            committedSettingsData: Data,
            mutation: ProviderMutation? = nil
        ) -> [AntigravityProviderProfile] {
            var list = AntigravitySettings.decode(from: committedSettingsData).providers
            switch mutation {
            case nil:
                return list
            case let .upsert(draft):
                let profile = draft.antigravityProfile()
                if let idx = list.firstIndex(where: { $0.id == profile.id }) {
                    list[idx] = profile
                } else {
                    list.append(profile)
                }
                return list
            case let .remove(providerID):
                list.removeAll { $0.id == providerID }
                return list
            }
        }

        struct FormSnapshot: Sendable {
            var commandPath: String
            var autoRun: Bool
            var logLevel: LogLevel
            var additionalConfigFolders: [String]
            var closePaneOnSessionEnd: Bool
            var exportTelemetry: Bool
            var detectFalseStops: Bool
            var nativeMode: String
            var nativeAgent: String
            var nativeAuthentication: String
            var formDefaultProviderID: String?
            var modelShortcutDefaults: [String: AgentModelShortcuts]
        }

        static func encode(
            pluginID: String,
            form: FormSnapshot,
            committedSettingsData: Data,
            explicitDefaultOverride: String?? = nil,
            providerMutation: ProviderMutation? = nil
        ) -> Data {
            let encoder = JSONEncoder()
            encoder.outputFormatting = .sortedKeys
            switch pluginID {
            case "claude-code":
                let persistedDefault = resolvedPersistedDefaultProviderID(
                    pluginID: pluginID,
                    committedSettingsData: committedSettingsData,
                    formDefaultProviderID: form.formDefaultProviderID,
                    explicitDefaultOverride: explicitDefaultOverride
                )
                let persistedProviders = resolvedClaudeProviders(
                    committedSettingsData: committedSettingsData,
                    mutation: providerMutation
                )
                let s = ClaudeCodeSettings(
                    commandPath: form.commandPath,
                    autoRun: form.autoRun,
                    logLevel: form.logLevel,
                    additionalConfigFolders: form.additionalConfigFolders,
                    closePaneOnSessionEnd: form.closePaneOnSessionEnd,
                    detectFalseStops: form.detectFalseStops,
                    providers: persistedProviders,
                    defaultProviderID: persistedDefault,
                    modelShortcutDefaults: form.modelShortcutDefaults
                )
                return (try? encoder.encode(s)) ?? Data()
            case "codex",
                 "traex":
                let persistedDefault = resolvedPersistedDefaultProviderID(
                    pluginID: pluginID,
                    committedSettingsData: committedSettingsData,
                    formDefaultProviderID: form.formDefaultProviderID,
                    explicitDefaultOverride: explicitDefaultOverride
                )
                let persistedProviders = resolvedCodexProviders(
                    pluginID: pluginID,
                    committedSettingsData: committedSettingsData,
                    mutation: providerMutation
                )
                let s = CodexSettings(
                    commandPath: form.commandPath,
                    autoRun: form.autoRun,
                    logLevel: form.logLevel,
                    closePaneOnSessionEnd: form.closePaneOnSessionEnd,
                    additionalConfigFolders: form.additionalConfigFolders,
                    exportTelemetry: form.exportTelemetry,
                    providers: persistedProviders,
                    defaultProviderID: persistedDefault,
                    modelShortcutDefaults: form.modelShortcutDefaults
                )
                return (try? encoder.encode(s)) ?? Data()
            case "antigravity":
                let persistedDefault = resolvedPersistedDefaultProviderID(
                    pluginID: pluginID,
                    committedSettingsData: committedSettingsData,
                    formDefaultProviderID: form.formDefaultProviderID,
                    explicitDefaultOverride: explicitDefaultOverride
                )
                let persistedProviders = resolvedAntigravityProviders(
                    committedSettingsData: committedSettingsData,
                    mutation: providerMutation
                )
                let committed = AntigravitySettings.decode(from: committedSettingsData)
                let persistedNativeAuth: String = if explicitDefaultOverride != nil {
                    ""
                } else {
                    committed.nativeAuthentication
                }
                let s = AntigravitySettings(
                    commandPath: form.commandPath,
                    autoRun: form.autoRun,
                    logLevel: form.logLevel,
                    additionalConfigFolders: form.additionalConfigFolders,
                    nativeMode: form.nativeMode,
                    nativeAgent: form.nativeAgent.trimmingCharacters(in: .whitespacesAndNewlines),
                    nativeAuthentication: persistedNativeAuth,
                    closePaneOnSessionEnd: form.closePaneOnSessionEnd,
                    providers: persistedProviders,
                    defaultProviderID: persistedDefault,
                    modelShortcutDefaults: form.modelShortcutDefaults
                )
                return (try? encoder.encode(s)) ?? Data()
            default:
                let s = SidecarPluginSettings(
                    commandPath: form.commandPath,
                    autoRun: form.autoRun,
                    logLevel: form.logLevel,
                    additionalConfigFolders: form.additionalConfigFolders,
                    nativeMode: form.nativeMode,
                    nativeAgent: form.nativeAgent.trimmingCharacters(in: .whitespacesAndNewlines),
                    nativeAuthentication: form.nativeAuthentication,
                    closePaneOnSessionEnd: form.closePaneOnSessionEnd
                )
                return (try? encoder.encode(s)) ?? Data()
            }
        }

        static func resolvedPersistedDefaultProviderID(
            pluginID: String,
            committedSettingsData: Data,
            formDefaultProviderID: String?,
            explicitDefaultOverride: String?? = nil
        ) -> String? {
            let candidate: String?
            if let explicitDefaultOverride {
                candidate = explicitDefaultOverride
            } else if ManagedAccountPlugin(rawValue: pluginID) != nil {
                // Default provider changes for managed account plugins flow
                // exclusively through `setDefaultProviderSelection` or explicit
                // provider deletion — ordinary form edits preserve the latest committed value.
                candidate = committedDefaultProviderID(pluginID: pluginID, settingsData: committedSettingsData)
            } else {
                candidate = formDefaultProviderID
            }
            if
                ManagedAccountPlugin(rawValue: pluginID) != nil,
                ManagedSubscriptionProviderID.isOfficialSubscription(candidate, pluginID: pluginID) {
                return nil
            }
            return candidate
        }
    }

    /// Safe Provider deletion workflow (`R51`): confirms Host settings removal
    /// FIRST before touching CtrlXVault or legacy Keychain, rolling back
    /// settings if Vault unbinding is cancelled or fails.
    @MainActor
    enum AgentProviderDeleteWorkflow {
        static func commit(
            pluginID: String,
            providerID: String,
            providerName: String,
            wasVaultManaged: Bool,
            secrets: SecretsService,
            vaultHelper: VaultHelperClient,
            persistRemoval: @MainActor () async -> String?,
            rollbackRemoval: @MainActor () async -> Void
        ) async -> String? {
            if let settingsError = await persistRemoval() {
                return settingsError
            }
            if wasVaultManaged {
                do {
                    try await vaultHelper.removeSecret(pluginID, providerID)
                } catch {
                    await rollbackRemoval()
                    return "Could not delete '\(providerName)' from CtrlXVault: \(error.localizedDescription)"
                }
            }
            let account = AgentProviderKeychainAccount.account(pluginID: pluginID, providerID: providerID)
            do {
                try await secrets.deleteSecret(account)
            } catch {
                return "The Provider credential could not be removed from Keychain: \(error.localizedDescription)"
            }
            return nil
        }
    }

    /// Coordinates saving a provider draft with Host validation and Keychain/Vault
    /// mutations so NO failure path (local Keychain write failure, Host settings
    /// rejection, Vault write/unbind error, or Touch ID cancellation) can ever
    /// delete or corrupt an existing CtrlXVault credential.
    @MainActor
    enum AgentProviderSaveWorkflow {
        /// Distinguishes an unchanged pre-filled legacy Keychain secret from a
        /// newly typed key (`R52`). Relying on whether THIS editor session
        /// pre-filled `originalLoadedLegacyKey` (rather than the dynamic
        /// post-open Vault state) ensures that an external `vault set` or
        /// `vault migrate` while the sheet is open never causes untouched
        /// legacy input to overwrite the newer Vault secret on rename.
        static func effectiveSubmittedKey(
            isNew: Bool,
            isExistingVaultManaged _: Bool,
            currentInput: String,
            originalLoadedLegacyKey: String?
        ) -> String {
            let trimmed = currentInput.trimmingCharacters(in: .whitespacesAndNewlines)
            if
                !isNew,
                let originalLoadedLegacyKey,
                trimmed == originalLoadedLegacyKey {
                return ""
            }
            return trimmed
        }

        static func commit(
            pluginID: String,
            original: AgentProviderDraft?,
            draft: AgentProviderDraft,
            trimmedKey: String,
            usesWriteOnlyVault: Bool,
            isExistingVaultManaged: Bool,
            isLoopback: Bool,
            isClaude: Bool,
            desiredAccessPolicy: VaultAccessPolicy? = nil,
            existingAccessPolicy: VaultAccessPolicy? = nil,
            expectedVaultRevision: VaultRevisionExpectation = .any,
            expectedKeychainRevision: VaultRevisionExpectation? = nil,
            expectedCurrentPolicy: VaultCurrentPolicyExpectation = .any,
            onPartialCommit: (@MainActor (_ providerID: String, _ targetPolicy: VaultAccessPolicy?) async -> Void)? = nil,
            onVaultMutated: (@MainActor () async -> Void)? = nil,
            secrets: SecretsService,
            vaultHelper: VaultHelperClient,
            persistSettings: @MainActor (AgentProviderDraft) async -> String?,
            rollbackSettings: @MainActor (AgentProviderDraft?, String) async -> Void
        ) async -> String? {
            var prepared = draft
            let providerID = prepared.providerID
            let normalizedHTTPS: String?

            // Only store or stay in Vault mode when the provider is ALREADY
            // Vault-managed OR the caller explicitly entered a new API key.
            // Leaving the key blank on an existing legacy provider preserves
            // its legacy Keychain storage mode instead of writing a broken
            // `vault_data_protection` config with no Vault Keychain item.
            let effectiveUsesVault = usesWriteOnlyVault && (isExistingVaultManaged || !trimmedKey.isEmpty)

            // Snapshot any pre-existing legacy/local secret before mutating
            // `SecretsService` so rejected settings or cancelled Vault unbind
            // restores the exact previous value/absence.
            var modifiedLocalAccount: String?
            var previousLocalSecret: String?
            let rollbackLocalSecret: () async -> Void = {
                guard let account = modifiedLocalAccount else { return }
                if let previousLocalSecret {
                    try? await secrets.storeSecret(previousLocalSecret, account)
                } else {
                    try? await secrets.deleteSecret(account)
                }
            }

            if effectiveUsesVault {
                do {
                    let normalized = try VaultLaunchSpec.normalizedBaseURLString(prepared.baseURL)
                    normalizedHTTPS = normalized
                    if trimmedKey.isEmpty, let original {
                        let originalNormalized = (try? VaultLaunchSpec.normalizedBaseURLString(original.baseURL)) ?? original.baseURL
                        if originalNormalized != normalized {
                            return "Changing Base URL on a Vault-protected provider requires re-entering the API key to re-bind the origin via Touch ID."
                        }
                        if isClaude && original.authKind != prepared.authKind {
                            return "Changing credential type on a Vault-protected provider requires re-entering the API key to update the Touch ID Vault binding."
                        }
                    }
                    prepared.baseURL = normalized
                    prepared.storageMode = VaultProviderStorageMode.vaultDataProtection.rawValue
                } catch {
                    return error.localizedDescription
                }
            } else {
                normalizedHTTPS = nil
                prepared.storageMode = isLoopback
                    ? VaultProviderStorageMode.directLoopback.rawValue
                    : VaultProviderStorageMode.legacyLoginKeychain.rawValue
                // Store optional local/legacy secret FIRST before modifying
                // settings or unbinding an existing Vault credential, keeping
                // a snapshot to restore on any downstream failure.
                if !trimmedKey.isEmpty {
                    let account = AgentProviderKeychainAccount.account(pluginID: pluginID, providerID: providerID)
                    do {
                        previousLocalSecret = try await secrets.loadSecret(account)
                    } catch {
                        return "The existing API key could not be read before saving: \(error.localizedDescription)"
                    }
                    do {
                        try await secrets.storeSecret(trimmedKey, account)
                        modifiedLocalAccount = account
                    } catch {
                        return "The API key could not be stored in Keychain: \(error.localizedDescription)"
                    }
                }
            }

            // Persist and validate settings on Host BEFORE mutating or removing
            // any Vault credential so rejected settings never touch Vault.
            if let settingsError = await persistSettings(prepared) {
                await rollbackLocalSecret()
                return settingsError
            }

            let resolvedAuthHeader: VaultAuthHeader = if isClaude {
                prepared.authKind == .authToken ? .anthropicAuthToken : .xAPIKey
            } else if pluginID == AntigravityPluginCore.pluginID {
                .xGoogAPIKey
            } else {
                .authorizationBearer
            }

            if effectiveUsesVault, !trimmedKey.isEmpty, let normalizedHTTPS {
                do {
                    if
                        desiredAccessPolicy != nil
                        || expectedVaultRevision != .any
                        || expectedKeychainRevision != nil
                        || expectedCurrentPolicy != .any {
                        // R02 / R06: Always honor the displayed policy AND
                        // pass the opened snapshot's index revision, Keychain
                        // revision, and observed Keychain policy expectations so
                        // stale edit forms cannot downgrade or overwrite a
                        // concurrent CLI replacement (even across index
                        // `partialCommit` or missing-index recovery).
                        _ = try await vaultHelper.setSecretWithPolicyChecked(
                            pluginID,
                            providerID,
                            normalizedHTTPS,
                            resolvedAuthHeader,
                            trimmedKey,
                            desiredAccessPolicy,
                            expectedVaultRevision,
                            expectedKeychainRevision,
                            expectedCurrentPolicy
                        )
                    } else {
                        _ = try await vaultHelper.setSecret(pluginID, providerID, normalizedHTTPS, resolvedAuthHeader, trimmedKey)
                    }
                    await onVaultMutated?()
                } catch let error as VaultError {
                    if case .partialCommit = error {
                        await onPartialCommit?(providerID, desiredAccessPolicy)
                    }
                    await rollbackSettings(original, providerID)
                    switch error {
                    case .revisionMismatch,
                         .entryAlreadyExists:
                        return "This Vault credential changed while the edit form was open. Close and reopen Edit to reload before saving."
                    default:
                        return error.localizedDescription
                    }
                } catch {
                    await rollbackSettings(original, providerID)
                    return error.localizedDescription
                }
            } else if
                effectiveUsesVault,
                trimmedKey.isEmpty,
                isExistingVaultManaged,
                let normalizedHTTPS,
                let desiredAccessPolicy,
                desiredAccessPolicy != existingAccessPolicy {
                do {
                    // R06: Pass opened snapshot's index + Keychain revision +
                    // Keychain policy expectations + URL + authHeader so stale
                    // edit forms never re-policy a concurrently replaced credential.
                    _ = try await vaultHelper.setPolicyChecked(
                        pluginID,
                        providerID,
                        desiredAccessPolicy,
                        expectedVaultRevision,
                        expectedKeychainRevision,
                        expectedCurrentPolicy,
                        normalizedHTTPS,
                        resolvedAuthHeader
                    )
                    await onVaultMutated?()
                } catch let error as VaultError {
                    if case .partialCommit = error {
                        await onPartialCommit?(providerID, desiredAccessPolicy)
                    }
                    await rollbackSettings(original, providerID)
                    if case .revisionMismatch = error {
                        return "This Vault credential changed while the edit form was open. Close and reopen Edit to reload before switching policy."
                    }
                    return error.localizedDescription
                } catch {
                    await rollbackSettings(original, providerID)
                    return error.localizedDescription
                }
            } else if !effectiveUsesVault && isExistingVaultManaged && isLoopback {
                do {
                    try await vaultHelper.removeSecret(pluginID, providerID)
                    await onVaultMutated?()
                } catch {
                    await rollbackSettings(original, providerID)
                    await rollbackLocalSecret()
                    return "Could not unbind existing CtrlXVault credential before switching to local loopback: \(error.localizedDescription)"
                }
            }

            return nil
        }
    }

    struct AgentProviderEditorSheet: View {
        let presentation: AgentProviderEditorPresentation
        let onSave: @MainActor (AgentProviderDraft) async -> String?
        let onRollback: @MainActor (AgentProviderDraft?, String) async -> Void
        let onPartialCommit: @MainActor (String, VaultAccessPolicy?) async -> Void
        let onCommitted: @MainActor (String?) async -> Void

        @Environment(\.dismiss) private var dismiss
        @Dependency(SecretsService.self) private var secrets
        @Dependency(VaultHelperClient.self) private var vaultHelper
        @Dependency(VaultMetadataClient.self) private var vaultMetadata

        @State private var draft: AgentProviderDraft
        @State private var contextWindowTokensText: String
        @State private var additionalModelsText: String
        @State private var apiKey = ""
        @State private var originalLoadedLegacyKey: String?
        @State private var isAPIKeyVisible = false
        @State private var hasStoredKey = false
        @State private var isLoadingKey = false
        @State private var isLoadingVaultState = false
        @State private var isSaving = false
        @State private var vaultStatus: VaultCapabilityStatus = .unavailable(reason: .helperNotFound)
        @State private var accessPolicy: VaultAccessPolicy = .defaultForNewProvider
        @State private var initialAccessPolicy: VaultAccessPolicy = .defaultForNewProvider
        @State private var initialRevisionExpectation: VaultRevisionExpectation = .absent
        @State private var initialKeychainRevisionExpectation: VaultRevisionExpectation? = .absent
        @State private var initialCurrentPolicyExpectation: VaultCurrentPolicyExpectation = .absent
        @State private var vaultIndexDesyncWarning: String?
        @State private var errorMessage: String?

        init(
            presentation: AgentProviderEditorPresentation,
            onSave: @escaping @MainActor (AgentProviderDraft) async -> String?,
            onRollback: @escaping @MainActor (AgentProviderDraft?, String) async -> Void = { _, _ in },
            onPartialCommit: @escaping @MainActor (String, VaultAccessPolicy?) async -> Void = { _, _ in },
            onCommitted: @escaping @MainActor (String?) async -> Void = { _ in }
        ) {
            self.presentation = presentation
            self.onSave = onSave
            self.onRollback = onRollback
            self.onPartialCommit = onPartialCommit
            self.onCommitted = onCommitted
            let original = presentation.original ?? AgentProviderDraft(pluginID: presentation.pluginID)
            _draft = State(initialValue: original)
            _additionalModelsText = State(initialValue: original.modelIDs.filter { $0 != original.model }.joined(separator: "\n"))
            _contextWindowTokensText = State(initialValue: original.contextWindowTokens.map(String.init) ?? "")
        }

        private var isNew: Bool {
            presentation.original == nil
        }

        private var isClaude: Bool {
            presentation.pluginID == ClaudeCodePluginCore.pluginID
        }

        private var isAntigravity: Bool {
            presentation.pluginID == AntigravityPluginCore.pluginID
        }

        private var supportsVault: Bool {
            ManagedAccountPlugin(rawValue: presentation.pluginID) != nil
        }

        private var isLoopbackURL: Bool {
            VaultLaunchSpec.isLoopbackBaseURL(draft.baseURL.trimmingCharacters(in: .whitespacesAndNewlines))
        }

        private var isExistingVaultManaged: Bool {
            guard supportsVault, let original = presentation.original else { return false }
            return original.storageMode == VaultProviderStorageMode.vaultDataProtection.rawValue
                || vaultMetadata.metadata(presentation.pluginID, original.providerID) != nil
        }

        /// True when the field must operate strictly write-only (already in
        /// CtrlXVault, or a brand-new HTTPS Provider when Vault is available).
        /// Existing legacy Providers stay honest about legacy storage until the
        /// user actually enters a replacement key or runs explicit Migrate (`R52`).
        private var isStrictWriteOnlyField: Bool {
            supportsVault && !isLoopbackURL && (isExistingVaultManaged || (isNew && vaultStatus.isAvailable))
        }

        private var effectiveSubmittedKey: String {
            AgentProviderSaveWorkflow.effectiveSubmittedKey(
                isNew: isNew,
                isExistingVaultManaged: isExistingVaultManaged,
                currentInput: apiKey,
                originalLoadedLegacyKey: originalLoadedLegacyKey
            )
        }

        private var shouldShowVaultPolicyPicker: Bool {
            supportsVault
                && !isLoopbackURL
                && (isExistingVaultManaged || (vaultStatus.isAvailable && (isNew || !effectiveSubmittedKey.isEmpty)))
        }

        private var presets: [VaultProviderPreset] {
            VaultProviderPreset.presets(for: presentation.pluginID)
        }

        private func applyPreset(_ preset: VaultProviderPreset) {
            draft.name = preset.defaultName
            draft.baseURL = preset.baseURL
            draft.model = preset.defaultModel
            additionalModelsText = preset.additionalModels.joined(separator: "\n")
            if isClaude {
                draft.authKind = preset.authHeader == .anthropicAuthToken ? .authToken : .apiKey
                draft.environmentKey = draft.authKind.environmentKey
            } else if isAntigravity {
                draft.environmentKey = "GEMINI_API_KEY"
            } else {
                draft.environmentKey = preset.environmentKey
            }
            draft.storageMode = preset.isLoopbackDirect ? VaultProviderStorageMode.directLoopback.rawValue : nil
        }

        var body: some View {
            Form {
                if isNew && !presets.isEmpty {
                    Section("Quick Preset") {
                        HStack(spacing: 8) {
                            Menu("Choose a Preset…") {
                                ForEach(presets) { preset in
                                    Button("\(preset.displayName) (\(preset.baseURL))") {
                                        applyPreset(preset)
                                    }
                                }
                            }
                            .accessibilityIdentifier("agentProviderPresetMenu")
                            Spacer()
                            Text("Pre-fills URL, models & auth header")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }

                Section("Provider") {
                    TextField("Name", text: $draft.name)
                        .accessibilityIdentifier("agentProviderName")
                }

                Section("Connection") {
                    TextField("Base URL", text: $draft.baseURL, prompt: Text("https://api.example.com"))
                        .autocorrectionDisabled()
                        .accessibilityIdentifier("agentProviderBaseURL")
                    TextField("Default model", text: $draft.model)
                        .autocorrectionDisabled()
                        .accessibilityIdentifier("agentProviderModel")
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Additional models (one per line)")
                        TextEditor(text: $additionalModelsText)
                            .font(.system(.body, design: .monospaced))
                            .frame(height: 72)
                            .border(.quaternary)
                            .autocorrectionDisabled()
                            .accessibilityLabel("Additional models, one per line")
                            .accessibilityIdentifier("agentProviderModels")
                    }
                    Text("The default model starts new sessions and forks. Additional models are available in /model. Reasoning and context settings below apply to this Provider's models.")
                        .font(.caption).foregroundStyle(.secondary)
                    if isClaude {
                        Picker("Default reasoning effort", selection: $draft.claudeReasoningEffort) {
                            Text("Use Claude Code default").tag(ClaudeReasoningEffort?.none)
                            ForEach(ClaudeReasoningEffort.allCases) { effort in
                                Text(effort.displayName).tag(Optional(effort))
                            }
                        }
                        .accessibilityIdentifier("agentProviderClaudeReasoningEffort")
                        Text("Passed as --effort to new sessions and forks that target this Provider. Leave it at the Claude Code default unless the Provider supports Claude's effort levels.")
                            .font(.caption).foregroundStyle(.secondary)
                        TextField("Context window (tokens)", text: $contextWindowTokensText, prompt: Text("e.g. 1000000"))
                            .autocorrectionDisabled()
                            .accessibilityIdentifier("agentProviderContextWindowTokens")
                        Text("Optional. Declares the model's real context window through CLAUDE_CODE_MAX_CONTEXT_TOKENS. Set this for custom models Claude Code does not recognize to remove its 200K-window warning.")
                            .font(.caption).foregroundStyle(.secondary)
                    } else if isAntigravity {
                        Toggle("Register custom models via agy customModelsConfig", isOn: $draft.customModelsEnabled)
                            .accessibilityIdentifier("agentProviderCustomModelsEnabled")
                        Text("Optional. Enable for Gemini-compatible gateways that serve custom model IDs not built into agy. Leave off for the official Gemini API.")
                            .font(.caption).foregroundStyle(.secondary)
                    } else {
                        Picker("Reasoning effort", selection: $draft.reasoningEffort) {
                            if draft.reasoningEffort == .some(.none) {
                                Text("Saved override").tag(Optional.some(CodexReasoningEffort.none)).disabled(true)
                            }
                            Text("Use CLI configuration").tag(CodexReasoningEffort?.none)
                            ForEach(CodexReasoningEffort.allCases.filter { $0 != .none }) { effort in
                                Text(effort.displayName).tag(Optional(effort))
                            }
                        }
                        .accessibilityIdentifier("agentProviderReasoningEffort")
                        Text("Overrides model_reasoning_effort for this Provider. Custom Providers expose these models and reasoning levels in the CLI's /model picker. Leave it at the CLI configuration default unless the endpoint supports reasoning effort.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }

                Section("Authentication") {
                    if isClaude {
                        Picker("Credential", selection: $draft.authKind) {
                            Text("API key (x-api-key)").tag(ClaudeProviderAuthKind.apiKey)
                            Text("Auth token (Bearer)").tag(ClaudeProviderAuthKind.authToken)
                        }
                        .onChange(of: draft.authKind) { draft.environmentKey = draft.authKind.environmentKey }
                        LabeledContent("Environment variable", value: draft.authKind.environmentKey)
                    } else if isAntigravity {
                        LabeledContent("Credential", value: "API key (x-goog-api-key)")
                        LabeledContent("Environment variable", value: "GEMINI_API_KEY")
                    } else {
                        TextField("Environment variable", text: $draft.environmentKey)
                            .autocorrectionDisabled()
                            .accessibilityIdentifier("agentProviderEnvironmentKey")
                    }
                    HStack {
                        Group {
                            if !isStrictWriteOnlyField && isAPIKeyVisible {
                                TextField(apiKeyPrompt, text: $apiKey)
                            } else {
                                SecureField(apiKeyPrompt, text: $apiKey)
                            }
                        }
                        .autocorrectionDisabled()
                        .textContentType(.password)
                        .privacySensitive()
                        .accessibilityIdentifier("agentProviderAPIKey")

                        if !isStrictWriteOnlyField {
                            Button {
                                isAPIKeyVisible.toggle()
                            } label: {
                                Label(
                                    isAPIKeyVisible ? "Hide API Key" : "Show API Key",
                                    symbol: isAPIKeyVisible ? .eyeSlash : .eye
                                )
                                .labelStyle(.iconOnly)
                                .frame(minWidth: 44, minHeight: 44)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.borderless)
                            .help(isAPIKeyVisible ? "Hide API Key" : "Show API Key")
                            .accessibilityIdentifier("agentProviderAPIKeyVisibility")
                        }
                    }
                    if let vaultIndexDesyncWarning {
                        Label(vaultIndexDesyncWarning, symbol: .exclamationmarkTriangle)
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }
                    if shouldShowVaultPolicyPicker {
                        Picker("Access policy", selection: $accessPolicy) {
                            Text("Remote (Remote Viewer & Workflow)").tag(VaultAccessPolicy.unattended)
                            Text("Touch ID (confirm every launch)").tag(VaultAccessPolicy.touchID)
                        }
                        .accessibilityIdentifier("agentProviderAccessPolicy")
                    }
                    if isExistingVaultManaged && !isLoopbackURL {
                        Label(
                            accessPolicy == .unattended
                                ? "Protected by CtrlXVault (Remote, write-only). Remote Viewer, Workflow, and lock-screen launches run without prompts after first unlock. Editing, deleting, or switching policy still requires local Touch ID / password. Other apps running as your macOS user can reach the bound upstream via CtrlXVault."
                                : "Protected by CtrlXVault (Touch ID, write-only). Every launch requires Touch ID / password on this Mac; lock-screen remote launches are blocked.",
                            symbol: accessPolicy == .touchID ? .lockFill : .shield
                        )
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        if accessPolicy != initialAccessPolicy && effectiveSubmittedKey.isEmpty {
                            Text("Saving will switch the CtrlXVault policy after local Touch ID / password confirmation — no need to re-enter the API key.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    } else if isNew && supportsVault && !isLoopbackURL && vaultStatus.isAvailable {
                        Label(
                            accessPolicy == .unattended
                                ? "Will be saved to CtrlXVault (Remote). Remote Viewer, Workflow, and lock-screen launches run without prompts after first unlock; Agents never see the real key. Other apps running as your macOS user can reach the bound upstream via CtrlXVault."
                                : "Will be saved to CtrlXVault (Touch ID). Every launch requires Touch ID / password on this Mac; Agents never see the real key.",
                            symbol: accessPolicy == .touchID ? .lockFill : .shield
                        )
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    } else if !isNew && !isExistingVaultManaged && supportsVault && !isLoopbackURL && vaultStatus.isAvailable {
                        Label(
                            effectiveSubmittedKey.isEmpty
                                ? "Stored in legacy login Keychain. Enter a new key or use Migrate to upgrade to CtrlXVault (Remote by default)."
                                : "New key will be saved to CtrlXVault (\(accessPolicy.badgeTitle)). Agents never see the real key.",
                            symbol: effectiveSubmittedKey.isEmpty
                                ? .exclamationmarkTriangle
                                : (accessPolicy == .touchID ? .lockFill : .shield)
                        )
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    } else if isLoopbackURL {
                        Text("Local loopback endpoint (http://127.0.0.1 / localhost). Connects directly without CtrlXVault; API key is optional.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        if hasStoredKey {
                            Text("A key is stored in legacy login Keychain. Enter a new value only to replace it.")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        Text("Stored in Keychain on this Host; never written to settings or sent to Viewers.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }

                if let errorMessage {
                    Section {
                        Text(errorMessage).foregroundStyle(.red).textSelection(.enabled)
                    }
                }

                Section {
                    HStack {
                        Spacer()
                        Button("Cancel", role: .cancel) { dismiss() }
                            .disabled(isSaving)
                        Button(isSaving ? "Saving…" : "Save") { Task { await save() } }
                            .buttonStyle(.borderedProminent)
                            .disabled(isSaving || isLoadingKey || isLoadingVaultState)
                            .keyboardShortcut(.return, modifiers: .command)
                    }
                }
            }
            .formStyle(.grouped)
            .frame(width: 520, height: 640)
            .task {
                isLoadingVaultState = supportsVault
                defer { isLoadingVaultState = false }
                if supportsVault {
                    vaultStatus = await vaultHelper.status()
                }
                guard let original = presentation.original else {
                    accessPolicy = .defaultForNewProvider
                    initialAccessPolicy = .defaultForNewProvider
                    initialRevisionExpectation = .absent
                    initialKeychainRevisionExpectation = .absent
                    initialCurrentPolicyExpectation = .absent
                    return
                }
                // Vault-managed keys are strictly write-only: never call loadSecret to echo plaintext.
                if isExistingVaultManaged {
                    let meta = vaultMetadata.metadata(presentation.pluginID, original.providerID)
                    var currentPolicy = meta?.effectiveAccessPolicy ?? .touchID
                    var liveKeychainPolicy: VaultAccessPolicy?
                    var matchedEntry: VaultPolicySyncEntry?
                    do {
                        let inspected = try await vaultHelper.inspectPolicies(
                            presentation.pluginID,
                            [(presentation.pluginID, original.providerID)]
                        )
                        if let match = inspected.first(where: { $0.providerID == original.providerID }) {
                            matchedEntry = match
                            liveKeychainPolicy = match.keychainPolicy
                            if match.isOutOfSync {
                                if let livePolicy = match.keychainPolicy {
                                    currentPolicy = livePolicy
                                    if let indexPolicy = match.indexPolicy {
                                        if match.bindingMismatch {
                                            vaultIndexDesyncWarning = "Vault index is out of sync with Keychain: the Keychain credential is bound to a different Base URL or authentication header (\(livePolicy.badgeTitle)). Re-enter the API key below to re-bind and restore the index."
                                        } else if match.bindingUnverifiable {
                                            vaultIndexDesyncWarning = "Vault index could not verify Keychain's URL and authentication header binding non-interactively (\(livePolicy.badgeTitle)). Re-enter the API key below to rewrite and restore the index."
                                        } else if livePolicy != indexPolicy {
                                            vaultIndexDesyncWarning = "Vault index is out of sync with Keychain: Keychain currently enforces \(livePolicy.badgeTitle) while the index shows \(indexPolicy.badgeTitle). Run Sync Index in Settings to reconcile, or switch policy / enter a new key to rewrite."
                                        } else if match.isRevisionOutOfSync {
                                            vaultIndexDesyncWarning = "Vault index revision is out of sync with Keychain (\(livePolicy.badgeTitle)). Run Sync Index in Settings to reconcile, or switch policy / enter a new key to rewrite."
                                        }
                                    } else {
                                        vaultIndexDesyncWarning = "Vault index is missing this provider while Keychain currently enforces \(livePolicy.badgeTitle). Switch policy or re-enter the API key to rewrite the Vault binding and restore the index."
                                    }
                                } else if match.indexPolicy != nil {
                                    vaultIndexDesyncWarning = "Vault index lists this provider, but no Keychain credential was found. Re-enter the API key to restore it."
                                } else {
                                    vaultIndexDesyncWarning = "This provider is configured for CtrlXVault, but no Keychain credential or Vault index entry was found. Re-enter the API key to restore it."
                                }
                            }
                        }
                    } catch {
                        vaultIndexDesyncWarning = "Could not verify Keychain policy against the Vault index (\(error.localizedDescription)). Switch policy or re-enter the API key to rewrite cleanly."
                    }
                    accessPolicy = currentPolicy
                    initialAccessPolicy = currentPolicy
                    // R02 / R06: Always capture index revision, Keychain
                    // revision, AND observed Keychain policy expectations
                    // (never `.any`) so stale forms cannot downgrade or
                    // overwrite concurrent CLI replacements even across
                    // missing-index recovery or same-policy `partialCommit`.
                    if let match = matchedEntry {
                        initialRevisionExpectation = if let meta {
                            meta.revision.map { .exact($0) } ?? .legacyWithoutRevision
                        } else {
                            .absent
                        }
                        initialCurrentPolicyExpectation = liveKeychainPolicy.map { .exact($0) } ?? .absent
                        initialKeychainRevisionExpectation = match.editorKeychainRevisionExpectation(indexMetadata: meta)
                    } else if let meta {
                        let exp: VaultRevisionExpectation = meta.revision.map { .exact($0) } ?? .legacyWithoutRevision
                        initialRevisionExpectation = exp
                        initialKeychainRevisionExpectation = exp
                        initialCurrentPolicyExpectation = .exact(meta.effectiveAccessPolicy)
                    } else {
                        initialRevisionExpectation = .absent
                        initialKeychainRevisionExpectation = .absent
                        initialCurrentPolicyExpectation = .absent
                    }
                    hasStoredKey = true
                    return
                }
                accessPolicy = .defaultForNewProvider
                initialAccessPolicy = .defaultForNewProvider
                initialRevisionExpectation = .absent
                initialKeychainRevisionExpectation = .absent
                initialCurrentPolicyExpectation = .absent
                isLoadingKey = true
                defer { isLoadingKey = false }
                let account = AgentProviderKeychainAccount.account(
                    pluginID: presentation.pluginID,
                    providerID: original.providerID
                )
                do {
                    let loaded = try await secrets.loadSecret(account) ?? ""
                    apiKey = loaded
                    originalLoadedLegacyKey = loaded.trimmingCharacters(in: .whitespacesAndNewlines)
                    hasStoredKey = !loaded.isEmpty
                } catch {
                    errorMessage = "The stored API key could not be read from Keychain."
                }
            }
        }

        private var apiKeyPrompt: String {
            if isLoopbackURL {
                return "API key (optional for local loopback)"
            }
            return hasStoredKey && !isNew ? "API key (leave blank to keep stored key)" : "API key"
        }

        private func save() async {
            guard !isSaving else { return }
            errorMessage = nil
            let name = draft.name.trimmingCharacters(in: .whitespacesAndNewlines)
            let baseURL = draft.baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
            let model = draft.model.trimmingCharacters(in: .whitespacesAndNewlines)
            let contextWindowTokens: Int?
            if isClaude {
                let value = contextWindowTokensText.trimmingCharacters(in: .whitespacesAndNewlines)
                if value.isEmpty {
                    contextWindowTokens = nil
                } else if let tokens = Int(value), ClaudeCodeSettings.isValidContextWindowTokens(tokens) {
                    contextWindowTokens = tokens
                } else {
                    errorMessage = "Enter a context window between 1 and 10,000,000 tokens, or leave it blank."
                    return
                }
            } else {
                contextWindowTokens = nil
            }
            let environmentKey: String = if isClaude {
                draft.authKind.environmentKey
            } else if isAntigravity {
                "GEMINI_API_KEY"
            } else {
                draft.environmentKey.trimmingCharacters(in: .whitespacesAndNewlines)
            }

            if let error = presentation.nameValidationError(for: draft) {
                errorMessage = error
                return
            }
            let loopback = VaultLaunchSpec.isLoopbackBaseURL(baseURL)
            let submittedKey = effectiveSubmittedKey
            let canUseVault = supportsVault && !loopback && (isExistingVaultManaged || vaultStatus.isAvailable)
            let effectiveUsesVault = canUseVault && (isExistingVaultManaged || !submittedKey.isEmpty)
            if effectiveUsesVault || (isAntigravity && !loopback) {
                do {
                    _ = try VaultLaunchSpec.normalizedBaseURLString(baseURL)
                } catch {
                    errorMessage = error.localizedDescription
                    return
                }
            } else {
                guard
                    let url = URL(string: baseURL), url.scheme == "http" || url.scheme == "https", url.host != nil
                else {
                    errorMessage = "Enter an absolute http:// or https:// Base URL."
                    return
                }
            }
            let models = AgentProviderModels.ids(defaultModel: model, models: additionalModelsText.components(separatedBy: .newlines))
            if isAntigravity {
                if !model.isEmpty || !models.isEmpty {
                    guard models.count <= 100, models.allSatisfy(AgentProviderModels.isValidID), !models.contains(where: { $0.hasPrefix("-") }) else {
                        errorMessage = "Enter up to 100 valid model IDs without spaces, leading '-', or control characters (under 200 bytes each)."
                        return
                    }
                }
            } else {
                guard AgentProviderModels.isValid(defaultModel: model, models: models) else {
                    errorMessage = "Enter a default model and up to 100 model IDs, without spaces or control characters (under 200 bytes each)."
                    return
                }
            }
            let environmentKeyIsValid = if isClaude {
                ClaudeCodeSettings.isValidEnvironmentKey(environmentKey)
            } else if isAntigravity {
                AntigravitySettings.isValidEnvironmentKey(environmentKey)
            } else {
                CodexSettings.isValidEnvironmentKey(environmentKey)
            }
            guard environmentKeyIsValid else {
                errorMessage = "Enter a valid environment variable name."
                return
            }
            guard !submittedKey.isEmpty || hasStoredKey || loopback else {
                errorMessage = "Enter the API key for this Provider."
                return
            }

            isSaving = true
            defer { isSaving = false }
            var candidate = draft
            candidate.name = name
            candidate.baseURL = baseURL
            candidate.model = model
            candidate.models = models
            candidate.environmentKey = environmentKey
            candidate.contextWindowTokens = contextWindowTokens

            var didMutateVault = false
            if
                let saveError = await AgentProviderSaveWorkflow.commit(
                    pluginID: presentation.pluginID,
                    original: presentation.original,
                    draft: candidate,
                    trimmedKey: submittedKey,
                    usesWriteOnlyVault: canUseVault,
                    isExistingVaultManaged: isExistingVaultManaged,
                    isLoopback: loopback,
                    isClaude: isClaude,
                    desiredAccessPolicy: effectiveUsesVault ? accessPolicy : nil,
                    existingAccessPolicy: isExistingVaultManaged ? initialAccessPolicy : nil,
                    expectedVaultRevision: initialRevisionExpectation,
                    expectedKeychainRevision: initialKeychainRevisionExpectation,
                    expectedCurrentPolicy: initialCurrentPolicyExpectation,
                    onPartialCommit: onPartialCommit,
                    onVaultMutated: { didMutateVault = true },
                    secrets: secrets,
                    vaultHelper: vaultHelper,
                    persistSettings: onSave,
                    rollbackSettings: onRollback
                ) {
                errorMessage = saveError
                return
            }

            await onCommitted(didMutateVault ? candidate.providerID : nil)
            dismiss()
        }
    }

    // MARK: - AgentConfigFolderRow

    /// A row in the config-folders list. Owns its install-status state and drives
    /// Install/Uninstall actions through `AppCoordinator`.
    ///
    /// - `configRoot: nil` → the default root row (not removable).
    /// - `configRoot: path` → an additional folder row (removable).
    private struct AgentConfigFolderRow: View {
        let pluginID: String
        /// The display path shown to the user (e.g. "~/.claude" or the actual path).
        let folderPath: String
        let isRemovable: Bool
        let onRemove: (() -> Void)?

        @Environment(AppCoordinator.self) private var coordinator

        @State private var status: PluginInstallStatus = .notInstalled
        @State private var busy = false
        @State private var error: String?

        /// `nil` for the default root, absolute path for additional folders.
        private var configRootArg: String? {
            // Default root rows use folderPath like "~/.claude" — these pass nil
            // (the coordinator resolves the default). Additional-folder rows pass
            // the real absolute path.
            isRemovable ? folderPath : nil
        }

        /// Stable identifier suffix for this row's controls. The default root row
        /// uses "default"; additional folders use their config-root path so each
        /// row's Install/Uninstall button is uniquely addressable.
        private var rowKey: String {
            configRootArg ?? "default"
        }

        var body: some View {
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    // Path label
                    Text(abbreviatedPath(folderPath))
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(folderPath)

                    Spacer()

                    // Status + action area
                    if busy {
                        ProgressView()
                            .controlSize(.small)
                    } else {
                        statusAndAction
                    }

                    // Remove button for non-default rows
                    if isRemovable {
                        Button {
                            onRemove?()
                        } label: {
                            Symbols.minusCircleFill.image
                                .foregroundStyle(.red)
                        }
                        .buttonStyle(.borderless)
                        .help("Remove this folder")
                    }
                }

                // Inline error below the row (sibling, not an overlay).
                if let error {
                    Text(error)
                        .font(.caption)
                        .foregroundStyle(.red)
                }
            }
            .accessibilityIdentifier("installStatus-\(pluginID)-\(rowKey)")
            .task(id: folderPath) {
                await refreshStatus()
            }
        }

        @ViewBuilder private var statusAndAction: some View {
            switch status {
            case let .installed(version):
                HStack(spacing: 6) {
                    Label(
                        version.map { "Installed v\($0)" } ?? "Installed",
                        symbol: .checkmarkCircleFill
                    )
                    .font(.caption)
                    .foregroundStyle(.green)

                    if pluginID == "codex" || pluginID == "traex" {
                        Button("Refresh") {
                            Task { await performInstall() }
                        }
                        .controlSize(.small)
                        .accessibilityIdentifier("refreshPlugin-\(pluginID)-\(rowKey)")
                        .help("Update CtrlX skills for this configuration. Start a new Agent session to use them.")
                    }

                    Button("Uninstall") {
                        Task { await performUninstall() }
                    }
                    .controlSize(.small)
                    .accessibilityIdentifier("uninstallPlugin-\(pluginID)-\(rowKey)")
                }

            case .notInstalled:
                Button("Install") {
                    Task { await performInstall() }
                }
                .controlSize(.small)
                .buttonStyle(.borderedProminent)
                .accessibilityIdentifier("installPlugin-\(pluginID)-\(rowKey)")

            case .agentUnavailable:
                Label("Agent not found", symbol: .exclamationmarkTriangle)
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .help("Install the \(pluginID) CLI to enable plugin installation for this folder")
                    .disabled(true)

            case let .checkFailed(message):
                Text("Check failed: \(message)")
                    .font(.caption)
                    .foregroundStyle(.red)
                Button("Retry") { Task { await refreshStatus() } }
            }
        }

        // MARK: - Actions

        @MainActor
        private func refreshStatus() async {
            status = await coordinator.pluginInstallStatus(id: pluginID, configRoot: configRootArg)
        }

        @MainActor
        private func performInstall() async {
            busy = true
            error = nil
            let result = await coordinator.installPlugin(id: pluginID, configRoot: configRootArg)
            error = result
            status = await coordinator.pluginInstallStatus(id: pluginID, configRoot: configRootArg)
            busy = false
        }

        @MainActor
        private func performUninstall() async {
            busy = true
            error = nil
            let result = await coordinator.uninstallPlugin(id: pluginID, configRoot: configRootArg)
            error = result
            status = await coordinator.pluginInstallStatus(id: pluginID, configRoot: configRootArg)
            busy = false
        }

        // MARK: - Helpers

        private func abbreviatedPath(_ path: String) -> String {
            let home = FileManager.default.homeDirectoryForCurrentUser.path
            if path.hasPrefix(home + "/") || path == home {
                return "~" + path.dropFirst(home.count)
            }
            return path
        }
    }
#endif
