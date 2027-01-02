import CtrlxNetworking
import SwiftUI

public struct OrbiterManagerRoute: Identifiable {
    public enum Page {
        case directory
        case create
        case reply(String, UUID)
        case settings(String)
    }

    public let id = UUID()
    let page: Page
    public init(_ page: Page) {
        self.page = page
    }
}

/// The local Host and both Viewers use the same configuration preview and
/// confirmation path. Opening or dismissing a preview has no side effects.
@MainActor
public struct OrbiterBotManager: View {
    private let route: OrbiterManagerRoute
    private let hostID: UUID
    private let endpoint: OrbieChatEndpoint
    private let drafts: OrbieChatDrafts?
    private let draftHost: String?
    private let currentConversationID: String?
    private let directorySource: RoomDirectorySource?
    private let onEditingChange: (@MainActor (Bool) -> Void)?
    private let select: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var directory: OrbiterDirectory?
    @State private var selected: OrbiterBot?
    @State private var savedBot: OrbiterBot?
    @State private var baseline: String?
    @State private var baselineMessageID: UUID?
    @State private var nextRun: Date?
    @State private var savedSchedule: OrbiterBot.Schedule?
    @State private var report: String?
    @State private var history: [OrbieChatConversation] = []
    @State private var working = false
    @State private var isCreatingDirectory = false
    @State private var issue: String?
    @State private var pendingState: OrbiterBot.State?
    @State private var confirmsClearBaseline = false
    @State private var runNowMessageID = UUID()

    public init(
        route: OrbiterManagerRoute,
        hostID: UUID,
        endpoint: OrbieChatEndpoint,
        drafts: OrbieChatDrafts? = nil,
        draftHost: String? = nil,
        currentConversationID: String? = nil,
        directorySource: RoomDirectorySource? = nil,
        onEditingChange: (@MainActor (Bool) -> Void)? = nil,
        select: @escaping (String) -> Void
    ) {
        self.route = route
        self.hostID = hostID
        self.endpoint = endpoint
        self.drafts = drafts
        self.draftHost = draftHost
        self.currentConversationID = currentConversationID
        self.directorySource = directorySource
        self.onEditingChange = onEditingChange
        self.select = select
    }

    package static func localDraftBlocksRunNow(drafts: OrbieChatDrafts?, host: String, conversationID: String) -> Bool {
        guard let drafts else { return false }
        return drafts.draft(host: host, conversation: conversationID).hasUnsentInput
    }

    private func hasLocalDraft(for conversationID: String) -> Bool {
        Self.localDraftBlocksRunNow(drafts: drafts, host: draftHost ?? endpoint.id, conversationID: conversationID)
    }

    public var body: some View {
        NavigationStack {
            Form {
                if let issue {
                    Text(issue).foregroundStyle(.red).textSelection(.enabled)
                }
                if let directory {
                    if let current = selected {
                        let bot = Binding(
                            get: { selected ?? current },
                            set: {
                                if selected != nil {
                                    selected = $0
                                }
                            }
                        )
                        let supportsManagement = (directory.managementVersion ?? 0) >= 1
                        let hasUnsaved = savedBot != nil && savedBot != current
                        if directory.lifecycleVersion == 1, current.revision > 0 {
                            lifecycle(current, hasUnsavedChanges: hasUnsaved)
                        }
                        if current.revision > 0, let baseline, !baseline.isEmpty {
                            baselineSection(baseline, canClear: supportsManagement && current.effectiveState != .deleted && baselineMessageID != nil)
                        }
                        BotEditor(
                            bot: bot,
                            zone: directory.timeZoneID,
                            availableEngines: directory.availableEngines ?? [],
                            directorySource: directorySource,
                            isCreatingDirectory: $isCreatingDirectory,
                            nextRun: savedSchedule == current.schedule ? nextRun : nil,
                            report: $report,
                            canRunNow: supportsManagement && current.revision > 0 && current.kind != .vocabulary && current.effectiveState == .active,
                            hasUnsavedChanges: hasUnsaved,
                            hasLocalDraft: hasLocalDraft(for: current.conversationID),
                            runNow: runNow
                        )
                        .id(current.id)
                    } else {
                        entries(directory)
                    }
                } else if !working {
                    Button("Try Again") { Task { await load() } }
                }
            }
            .formStyle(.grouped)
            .disabled(working)
            .overlay {
                if working {
                    ProgressView()
                }
            }
            .navigationTitle(selected.map { $0.revision > 0 ? "Orbiter Settings" : "Create Orbiter" } ?? "Manage Orbiters")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(selected == nil ? "Close" : "Cancel") {
                        if case .directory = route.page, selected != nil {
                            resetEditorSelection()
                        } else {
                            dismiss()
                        }
                    }.disabled(working)
                }
                if let bot = selected {
                    ToolbarItem(placement: .confirmationAction) {
                        Button(bot.revision > 0 ? "Save" : bot.kind == .vocabulary ? "Enable" : "Create") {
                            perform {
                                let response = try await endpoint.request(.saveBot(bot), hostID: hostID)
                                guard let id = response.createdConversationID else { throw AgentWorkflowError("The Host did not confirm this change.") }
                                if bot.effectiveState == .archived {
                                    resetEditorSelection()
                                    try await fetch(0)
                                } else {
                                    open(id)
                                }
                            }
                        }.disabled(working || isCreatingDirectory || bot.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || bot.instructions.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }
            }
        }
        .confirmationDialog("Delete this Orbiter? Its Agent tab, files and historical receipts are kept.", isPresented: Binding(get: { pendingState == .deleted }, set: {
            if !$0 {
                pendingState = nil
            }
        }), titleVisibility: .visible) {
            Button("Delete Orbiter", role: .destructive) { changeState(.deleted) }
        }
        .confirmationDialog("Clear the saved comparison baseline? Future verified checks will start a fresh baseline. Saved chat messages are kept.", isPresented: $confirmsClearBaseline, titleVisibility: .visible) {
            Button("Clear Baseline", role: .destructive) { clearBaseline() }
        }
        .interactiveDismissDisabled(working || isCreatingDirectory)
        .onChange(of: selected != nil, initial: true) { _, editing in
            onEditingChange?(editing)
        }
        .onDisappear {
            onEditingChange?(false)
        }
        .task { await load() }
        #if os(macOS)
            .frame(minWidth: 460, idealWidth: 490, minHeight: 400, idealHeight: 520)
        #endif
    }

    private func lifecycle(_ bot: OrbiterBot, hasUnsavedChanges: Bool) -> some View {
        Section("Availability") {
            Text(bot.effectiveState.rawValue.capitalized)
            if bot.effectiveState != .active {
                Button("Enable Orbiter") { changeState(.active) }
                    .disabled(hasUnsavedChanges)
            }
            if bot.effectiveState == .active {
                Button("Disable Orbiter") { changeState(.disabled) }
                    .disabled(hasUnsavedChanges)
            }
            if bot.effectiveState != .archived {
                Button("Archive Orbiter") { changeState(.archived) }
                    .disabled(hasUnsavedChanges)
            }
            Button("Delete Orbiter…", role: .destructive) { pendingState = .deleted }
                .disabled(hasUnsavedChanges)
            Text(hasUnsavedChanges
                ? "Save or discard your edits before changing availability."
                : "Archive hides this assistant from chat. Disable pauses new tasks and its schedule. Existing tabs and results are kept.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private func baselineSection(_ text: String, canClear: Bool) -> some View {
        Section("Comparison baseline") {
            DisclosureGroup("Saved comparison baseline") {
                Text(text).font(.caption).textSelection(.enabled)
            }
            if canClear {
                Button("Clear Baseline…", role: .destructive) { confirmsClearBaseline = true }
            }
            Text("Updated only after a verified check reports changes. Clearing lets the next check establish a new baseline.").font(.caption).foregroundStyle(.secondary)
        }
    }

    private func clearBaseline() {
        guard let bot = selected, let expectedBaselineMessageID = baselineMessageID else { return }
        perform {
            let response = try await endpoint.request(
                .clearBotBaseline(id: bot.conversationID, revision: bot.revision, expectedBaselineMessageID: expectedBaselineMessageID),
                hostID: hostID
            )
            confirmsClearBaseline = false
            if let updated = response.bot {
                savedBot = updated
                if var current = selected {
                    current.revision = updated.revision
                    selected = current
                } else {
                    selected = updated
                }
                savedSchedule = updated.schedule
            }
            baseline = response.baseline
            baselineMessageID = response.baselineMessageID
            nextRun = response.nextRun
            issue = response.scheduleIssue
            runNowMessageID = UUID()
        }
    }

    private func runNow() {
        guard let bot = selected else { return }
        if hasLocalDraft(for: bot.conversationID) {
            issue = "Send or clear your draft on this device before running this Orbiter."
            return
        }
        let messageID = runNowMessageID
        perform {
            _ = try await endpoint.request(.runBotNow(id: bot.conversationID, revision: bot.revision, messageID: messageID), hostID: hostID)
            runNowMessageID = UUID()
            open(bot.conversationID)
        }
    }

    private func changeState(_ state: OrbiterBot.State) {
        guard let bot = selected else { return }
        let targetID = bot.conversationID
        perform {
            _ = try await endpoint.request(.changeBotState(id: targetID, revision: bot.revision, state: state), hostID: hostID)
            pendingState = nil
            let shouldResetSelection = (state == .archived || state == .deleted)
                && (currentConversationID == nil || currentConversationID == targetID)
            if case .settings = route.page {
                if shouldResetSelection {
                    select(OrbieChatWire.mainConversation)
                }
                dismiss()
                return
            }
            resetEditorSelection()
            try await fetch(0)
            if shouldResetSelection {
                select(OrbieChatWire.mainConversation)
            }
        }
    }

    @ViewBuilder
    private func entries(_ directory: OrbiterDirectory) -> some View {
        Section("My Orbiters") {
            ForEach(directory.bots) { item in
                HStack {
                    Button { open(item.id) } label: {
                        HStack(spacing: 6) {
                            Text(item.title)
                            if item.isDisabled {
                                Text("Disabled")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(.secondary.opacity(0.14), in: Capsule())
                            }
                        }
                    }
                    Spacer()
                    Button("Settings") {
                        perform {
                            let response = try await endpoint.request(.orbiterSettings(id: item.id), hostID: hostID)
                            applyLoadedSettings(response)
                        }
                    }
                }.buttonStyle(.borderless)
            }
            Button("Create Orbiter…") {
                resetEditorSelection()
                selected = newBot(directory)
            }
        }
        if let archived = directory.archived, !archived.isEmpty {
            Section("Archived Orbiters") {
                ForEach(archived) { item in
                    Button(item.title) {
                        perform {
                            let response = try await endpoint.request(.orbiterSettings(id: item.id), hostID: hostID)
                            applyLoadedSettings(response)
                        }
                    }
                }
            }
        }
        if directory.vocabularyID == nil {
            Section("Built in") {
                Button("Enable Vocabulary Assistant…") {
                    resetEditorSelection()
                    var bot = newBot(directory)
                    bot.kind = .vocabulary
                    bot.icon = "📖"
                    bot.name = "Vocabulary"
                    bot.instructions = "Collect only explicitly provided terms and confirmed aliases. Never infer additional words or permissions."
                    selected = bot
                }
                Text("Review and enable once to collect words directly or through Orbie. Existing vocabulary is kept.").font(.caption).foregroundStyle(.secondary)
            }
        }
        if !history.isEmpty {
            Section("Earlier Agents") {
                Text("Open a previous conversation to continue it or save a verified reply as an Orbiter. Its original tab stays in place.").font(.caption).foregroundStyle(.secondary)
                ForEach(history) { item in Button(item.title) { open(item.id) } }
                if let offset = directory.nextOffset {
                    Button("Load More Earlier Agents") { perform { try await fetch(offset) } }
                }
            }
        }
    }

    private func open(_ id: String) {
        dismiss()
        select(id)
    }

    private func newBot(_ directory: OrbiterDirectory) -> OrbiterBot {
        var bot = OrbiterBot()
        bot.engine = directory.engine
        bot.providerID = directory.providerID
        return bot
    }

    private func fetch(_ offset: Int) async throws {
        let response = try await endpoint.request(.orbiterDirectory(offset: offset), hostID: hostID)
        guard let page = response.directory else { throw AgentWorkflowError("Update the Host Mac to manage Orbiters.") }
        directory = page
        if offset == 0 {
            history = []
        }
        history += page.history.filter { item in !history.contains { $0.id == item.id } }
    }

    private func resetEditorSelection() {
        selected = nil
        savedBot = nil
        baseline = nil
        baselineMessageID = nil
        issue = nil
        report = nil
        nextRun = nil
        savedSchedule = nil
        confirmsClearBaseline = false
        runNowMessageID = UUID()
    }

    private func applyLoadedSettings(_ response: OrbieChatResponse) {
        selected = response.bot
        savedBot = response.bot
        baseline = response.baseline
        baselineMessageID = response.baselineMessageID
        nextRun = response.nextRun
        savedSchedule = response.bot?.schedule
        report = nil
        issue = response.scheduleIssue
        confirmsClearBaseline = false
        runNowMessageID = UUID()
    }

    private func load() async {
        guard !working else { return }
        working = true
        defer { working = false }
        do {
            issue = nil
            try await fetch(0)
            guard let directory else { return }
            switch route.page {
            case .directory: break
            case .create:
                resetEditorSelection()
                selected = newBot(directory)
            case let .reply(id, messageID):
                resetEditorSelection()
                let response = try await endpoint.request(.orbiterDraft(conversationID: id, messageID: messageID), hostID: hostID)
                selected = response.bot
                report = response.report
            case let .settings(id):
                resetEditorSelection()
                let response = try await endpoint.request(.orbiterSettings(id: id), hostID: hostID)
                applyLoadedSettings(response)
            }
        } catch { issue = error.localizedDescription }
    }

    private func perform(_ action: @escaping @MainActor () async throws -> Void) {
        guard !working else { return }
        working = true
        issue = nil
        Task {
            defer { working = false }
            do { try await action() } catch { issue = error.localizedDescription }
        }
    }
}

@MainActor
private struct BotEditor: View {
    private static let iconPresets = ["✦", "📖", "🔍", "📊", "🛠", "📝", "🔔", "🧭"]

    @Binding var bot: OrbiterBot
    let zone: String
    let availableEngines: [OrbiterEngineOption]
    let directorySource: RoomDirectorySource?
    @Binding var isCreatingDirectory: Bool
    let nextRun: Date?
    @Binding var report: String?
    let canRunNow: Bool
    let hasUnsavedChanges: Bool
    let hasLocalDraft: Bool
    let runNow: () -> Void
    @State private var referencesExpanded: Bool
    @State private var executionExpanded = false
    @State private var showsDirectoryBrowser = false
    @State private var draftDirectory = ""
    @State private var includeHidden: Bool

    init(
        bot: Binding<OrbiterBot>,
        zone: String,
        availableEngines: [OrbiterEngineOption] = [],
        directorySource: RoomDirectorySource? = nil,
        isCreatingDirectory: Binding<Bool> = .constant(false),
        nextRun: Date?,
        report: Binding<String?>,
        canRunNow: Bool,
        hasUnsavedChanges: Bool,
        hasLocalDraft: Bool,
        runNow: @escaping () -> Void
    ) {
        self._bot = bot
        self.zone = zone
        self.availableEngines = availableEngines
        self.directorySource = directorySource
        self._isCreatingDirectory = isCreatingDirectory
        self.nextRun = nextRun
        self._report = report
        self.canRunNow = canRunNow
        self.hasUnsavedChanges = hasUnsavedChanges
        self.hasLocalDraft = hasLocalDraft
        self.runNow = runNow
        let value = bot.wrappedValue
        _referencesExpanded = State(initialValue: report.wrappedValue != nil || !value.memory.isEmpty || !value.materials.isEmpty)
        _includeHidden = State(initialValue: FileOpeningPreferences.currentShowHiddenFilesByDefault())
    }

    private var initialBrowseDirectory: String {
        let trimmed = bot.directory.trimmingCharacters(in: .whitespacesAndNewlines)
        return RoomDirectoryPath.isValid(trimmed) ? trimmed : "~/"
    }

    private var engineChoices: [OrbiterEngineOption] {
        var options = availableEngines
        if options.isEmpty {
            options = OrbieChatWire.engineIDs.sorted().map { OrbiterEngineOption(id: $0, name: Self.fallbackEngineName($0)) }
        }
        if !options.contains(where: { $0.id == bot.engine }) {
            options.append(OrbiterEngineOption(id: bot.engine, name: Self.fallbackEngineName(bot.engine)))
        }
        return options
    }

    private var selectedEngineOption: OrbiterEngineOption? {
        engineChoices.first { $0.id == bot.engine }
    }

    private static func fallbackEngineName(_ id: String) -> String {
        switch id {
        case "codex": "Codex"
        case "claude-code": "Claude Code"
        case "antigravity": "Antigravity"
        case "traex": "Traex"
        default: id
        }
    }

    var body: some View {
        Section("Assistant") {
            TextField("Name", text: $bot.name)
            TextField("Duties and scope", text: $bot.instructions, axis: .vertical).lineLimit(2...8)
            if bot.kind == .vocabulary {
                Text("Send /collect followed by comma-separated terms. Only confirmed input is added after verification.").font(.caption)
            }
            Text("Saving does not run a task or grant new permissions.").font(.caption).foregroundStyle(.secondary)
        }
        Section("Schedule · \(zone)") {
            Picker("Run", selection: $bot.schedule.frequency) {
                Text("On demand").tag(OrbiterBot.Frequency.manual)
                Text("Daily").tag(OrbiterBot.Frequency.daily)
                Text("Weekly").tag(OrbiterBot.Frequency.weekly)
            }
            if bot.schedule.frequency != .manual {
                if bot.schedule.frequency == .weekly {
                    Picker("Day", selection: $bot.schedule.weekday) {
                        ForEach(1...7, id: \.self) { n in Text(Calendar.current.weekdaySymbols[n - 1]).tag(n) }
                    }
                }
                HStack {
                    Picker("Hour", selection: $bot.schedule.hour) { ForEach(0..<24, id: \.self) { Text(String(format: "%02d", $0)) } }
                    Picker("Minute", selection: $bot.schedule.minute) { ForEach(0..<60, id: \.self) { Text(String(format: "%02d", $0)) } }
                }.pickerStyle(.menu)
                Picker("Notify", selection: $bot.schedule.changesOnly) {
                    Text("Important changes and failures").tag(true)
                    Text("Every result").tag(false)
                }
                if let nextDate {
                    Text("Next run · \(nextDate)").font(.caption).foregroundStyle(.secondary)
                }
            }
            if canRunNow {
                Button("Run Now", action: runNow)
                    .disabled(hasUnsavedChanges || hasLocalDraft)
                Text(runNowCaption)
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        Section {
            DisclosureGroup(isExpanded: $referencesExpanded) {
                TextField("Preferences for this Orbiter only", text: $bot.memory, axis: .vertical).lineLimit(1...6)
                ForEach(bot.materials.indices, id: \.self) { index in
                    VStack(alignment: .leading) {
                        TextField("Reference or source", text: Binding(get: { bot.materials.indices.contains(index) ? bot.materials[index] : "" }, set: {
                            if bot.materials.indices.contains(index) {
                                bot.materials[index] = $0
                            }
                        }), axis: .vertical).lineLimit(1...8)
                        Button("Remove", role: .destructive) { bot.materials.remove(at: index) }.buttonStyle(.borderless)
                    }
                }
                if let report {
                    DisclosureGroup("Review reply excerpt") {
                        Text(report).textSelection(.enabled)
                        Button("Include as a reference") {
                            bot.materials.append(report)
                            self.report = nil
                        }
                    }
                }
                Button("Add Reference") { bot.materials.append("") }.disabled(bot.materials.count >= 24)
            } label: {
                HStack {
                    Text("References & memory")
                    Spacer()
                    if !bot.materials.isEmpty {
                        Text("\(bot.materials.count)").font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
        }
        Section {
            Button {
                executionExpanded.toggle()
            } label: {
                HStack(spacing: 6) {
                    Symbols.chevronRight.image
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .rotationEffect(.degrees(executionExpanded ? 90 : 0))
                        .accessibilityHidden(true)
                    Text("Advanced execution")
                    Spacer()
                    Text("\(bot.icon) · \(selectedEngineOption?.name ?? bot.engine)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("orbiter-bot-advanced-execution")
            .accessibilityValue(executionExpanded ? "expanded" : "collapsed")

            if executionExpanded {
                VStack(alignment: .leading, spacing: 6) {
                    TextField("Icon", text: $bot.icon)
                    HStack(spacing: 6) {
                        ForEach(Self.iconPresets, id: \.self) { glyph in
                            Button(glyph) { bot.icon = glyph }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                                .tint(bot.icon == glyph ? OrbieChatStyle.accent : nil)
                        }
                    }
                    Text("Use a single emoji or symbol without spaces.").font(.caption2).foregroundStyle(.secondary)
                }
                TextField("Working folder (default private)", text: $bot.directory)
                    .autocorrectionDisabled()
                #if os(iOS)
                    .textInputAutocapitalization(.never)
                #endif
                    .disabled(isCreatingDirectory)
                    .accessibilityIdentifier("orbiter-bot-working-directory")
                if let directorySource {
                    Button {
                        showsDirectoryBrowser.toggle()
                    } label: {
                        HStack(spacing: 6) {
                            Symbols.chevronRight.image
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.secondary)
                                .rotationEffect(.degrees(showsDirectoryBrowser ? 90 : 0))
                                .accessibilityHidden(true)
                            Text("Choose Folder…")
                            Spacer()
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(isCreatingDirectory)
                    .accessibilityIdentifier("orbiter-bot-choose-directory-toggle")
                    .accessibilityValue(showsDirectoryBrowser ? "expanded" : "collapsed")
                    .onChange(of: showsDirectoryBrowser) { _, expanded in
                        if expanded, draftDirectory.isEmpty {
                            draftDirectory = initialBrowseDirectory
                        }
                    }

                    if showsDirectoryBrowser {
                        VStack(alignment: .leading, spacing: 8) {
                            TextField(
                                "Folder on Host",
                                text: $draftDirectory,
                                prompt: Text(initialBrowseDirectory)
                            )
                            .textFieldStyle(.roundedBorder)
                            .autocorrectionDisabled()
                            #if os(iOS)
                                .textInputAutocapitalization(.never)
                            #endif
                                .disabled(isCreatingDirectory)
                                .accessibilityIdentifier("orbiter-bot-directory-draft")
                            RoomDirectoryBrowser(
                                path: Binding(
                                    get: { draftDirectory.isEmpty ? initialBrowseDirectory : draftDirectory },
                                    set: { draftDirectory = $0 }
                                ),
                                source: directorySource,
                                includeHidden: $includeHidden,
                                isCreatingDirectory: $isCreatingDirectory
                            )
                            HStack {
                                Button("Use This Folder") {
                                    let chosen = draftDirectory.isEmpty ? initialBrowseDirectory : draftDirectory
                                    bot.directory = chosen
                                    showsDirectoryBrowser = false
                                }
                                .buttonStyle(.borderless)
                                .disabled(
                                    isCreatingDirectory
                                        || !RoomDirectoryPath.isValid(draftDirectory.isEmpty ? initialBrowseDirectory : draftDirectory)
                                )
                                .accessibilityIdentifier("orbiter-bot-confirm-directory")
                                if !bot.directory.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                                    Button("Use Default Private") {
                                        bot.directory = ""
                                        draftDirectory = ""
                                        showsDirectoryBrowser = false
                                    }
                                    .buttonStyle(.borderless)
                                    .disabled(isCreatingDirectory)
                                    .accessibilityIdentifier("orbiter-bot-reset-directory")
                                }
                            }
                        }
                        .padding(.vertical, 4)
                    }
                }
                Picker("Engine", selection: $bot.engine) {
                    ForEach(engineChoices) { option in
                        Text(option.name).tag(option.id)
                    }
                }.onChange(of: bot.engine) { bot.providerID = nil }
                if let providers = selectedEngineOption?.providers, !providers.isEmpty {
                    Picker("Provider", selection: Binding(get: { bot.providerID ?? "" }, set: { bot.providerID = $0.isEmpty ? nil : $0 })) {
                        Text("Host Default").tag("")
                        ForEach(providers) { provider in
                            Text(provider.name).tag(provider.id)
                        }
                    }
                } else {
                    TextField("Provider ID (optional)", text: Binding(get: { bot.providerID ?? "" }, set: { bot.providerID = $0.isEmpty ? nil : $0 }))
                }
                Text("Changing the engine or workspace starts a fresh Agent on next use. Your messages and the old tab are kept.").font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private var runNowCaption: String {
        if hasUnsavedChanges {
            return "Save changes before running now."
        }
        if hasLocalDraft {
            return "Send or clear your draft on this device before running now."
        }
        if bot.schedule.frequency == .manual {
            return "Runs the configured duties once now."
        }
        return "Runs the configured duties once now without changing the next scheduled time."
    }

    private var nextDate: String? {
        guard let timeZone = TimeZone(identifier: zone) else { return nil }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        guard let date = nextRun ?? bot.schedule.next(after: Date(), calendar: calendar) else { return nil }
        let formatter = DateFormatter()
        formatter.timeZone = timeZone
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        return formatter.string(from: date)
    }
}
