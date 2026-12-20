import CtrlxNetworking
import SwiftUI

public struct OrbiterManagerRoute: Identifiable {
    public enum Page {
        case directory
        case create
        case reply(String, UUID)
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
    private let select: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var directory: OrbiterDirectory?
    @State private var selected: OrbiterBot?
    @State private var nextRun: Date?
    @State private var savedSchedule: OrbiterBot.Schedule?
    @State private var report: String?
    @State private var history: [OrbieChatConversation] = []
    @State private var working = false
    @State private var issue: String?
    @State private var pendingState: OrbiterBot.State?

    public init(route: OrbiterManagerRoute, hostID: UUID, endpoint: OrbieChatEndpoint, select: @escaping (String) -> Void) {
        self.route = route
        self.hostID = hostID
        self.endpoint = endpoint
        self.select = select
    }

    public var body: some View {
        NavigationStack {
            Form {
                if let issue {
                    Text(issue).foregroundStyle(.red).textSelection(.enabled)
                }
                if let directory {
                    if let bot = Binding($selected) {
                        if directory.lifecycleVersion == 1, let current = selected, current.revision > 0 {
                            lifecycle(current)
                        }
                        BotEditor(bot: bot, zone: directory.timeZoneID, nextRun: savedSchedule == bot.wrappedValue.schedule ? nextRun : nil, report: $report)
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
                            selected = nil
                            issue = nil
                            report = nil
                            nextRun = nil
                            savedSchedule = nil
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
                                open(id)
                            }
                        }.disabled(working || bot.name.isEmpty || bot.instructions.isEmpty)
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
        .interactiveDismissDisabled(working)
        .task { await load() }
        #if os(macOS)
            .frame(minWidth: 460, idealWidth: 490, minHeight: 400, idealHeight: 520)
        #endif
    }

    private func lifecycle(_ bot: OrbiterBot) -> some View {
        Section("Availability") {
            Text(bot.effectiveState.rawValue.capitalized)
            if bot.effectiveState != .active {
                Button("Enable Orbiter") { changeState(.active) }
            }
            if bot.effectiveState == .active {
                Button("Disable Orbiter") { changeState(.disabled) }
            }
            if bot.effectiveState != .archived {
                Button("Archive Orbiter") { changeState(.archived) }
            }
            Button("Delete Orbiter…", role: .destructive) { pendingState = .deleted }
            Text("Archive hides this assistant from chat. Disable pauses new tasks and its schedule. Existing tabs and results are kept.").font(.caption).foregroundStyle(.secondary)
        }
    }

    private func changeState(_ state: OrbiterBot.State) {
        guard let bot = selected else { return }
        perform {
            _ = try await endpoint.request(.changeBotState(id: bot.conversationID, revision: bot.revision, state: state), hostID: hostID)
            pendingState = nil
            selected = nil
            try await fetch(0)
            if state == .archived || state == .deleted {
                select(OrbieChatWire.mainConversation)
            }
        }
    }

    @ViewBuilder
    private func entries(_ directory: OrbiterDirectory) -> some View {
        Section("My Orbiters") {
            ForEach(directory.bots) { item in
                HStack {
                    Button(item.title) { open(item.id) }
                    Spacer()
                    Button("Settings") {
                        perform {
                            let response = try await endpoint.request(.orbiterSettings(id: item.id), hostID: hostID)
                            selected = response.bot
                            nextRun = response.nextRun
                            savedSchedule = response.bot?.schedule
                            issue = response.scheduleIssue
                        }
                    }
                }.buttonStyle(.borderless)
            }
            Button("Create Orbiter…") { selected = newBot(directory) }
        }
        if let archived = directory.archived, !archived.isEmpty {
            Section("Archived Orbiters") {
                ForEach(archived) { item in
                    Button(item.title) {
                        perform {
                            let response = try await endpoint.request(.orbiterSettings(id: item.id), hostID: hostID)
                            selected = response.bot
                            nextRun = response.nextRun
                            savedSchedule = response.bot?.schedule
                        }
                    }
                }
            }
        }
        if directory.vocabularyID == nil {
            Section("Built in") {
                Button("Enable Vocabulary Assistant…") {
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
                    Button("Earlier Agents") { perform { try await fetch(offset) } }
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
            case .create: selected = newBot(directory)
            case let .reply(id, messageID):
                let response = try await endpoint.request(.orbiterDraft(conversationID: id, messageID: messageID), hostID: hostID)
                selected = response.bot
                report = response.report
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
    @Binding var bot: OrbiterBot
    let zone: String
    let nextRun: Date?
    @Binding var report: String?

    var body: some View {
        Section("Assistant") {
            TextField("Name", text: $bot.name)
            TextField("Duties and scope", text: $bot.instructions, axis: .vertical).lineLimit(2...8)
            if bot.kind == .vocabulary {
                Text("Send /collect followed by comma-separated terms. Only confirmed input is added after verification.").font(.caption)
            }
            Text("Saving does not run a task or grant new permissions.").font(.caption).foregroundStyle(.secondary)
        }
        Section("References & memory") {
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
                    Button("Include as a reference") { bot.materials.append(report)
                        self.report = nil
                    }
                }
            }
            Button("Add Reference") { bot.materials.append("") }.disabled(bot.materials.count >= 24)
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
        }
        Section("Execution on Host") {
            TextField("Icon", text: $bot.icon)
            TextField("Working directory (default private)", text: $bot.directory)
            Picker("Engine", selection: $bot.engine) {
                ForEach(OrbieChatWire.engineIDs.sorted(), id: \.self) { engine in Text(engine).tag(engine) }
            }.onChange(of: bot.engine) { bot.providerID = nil }
            TextField("Provider ID (optional)", text: Binding(get: { bot.providerID ?? "" }, set: { bot.providerID = $0.isEmpty ? nil : $0 }))
            Text("Changing the engine or workspace starts a fresh Agent on next use. Your messages and the old tab are kept.").font(.caption).foregroundStyle(.secondary)
        }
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
