import CtrlxNetworking
import SwiftUI

enum AgentForkDestination: Sendable, Equatable {
    case currentDirectory
    case otherDirectory(String)
    case worktree
}

@MainActor
public struct AgentForkConfiguration: Identifiable {
    public let id = UUID()
    let sources: [AgentForkSource]
    let directorySource: RoomDirectorySource?
    let prepare: @MainActor (AgentForkSource) async throws -> AgentForkPreparation
    let fork: @MainActor (ForkAgentSession) async throws -> Void

    public init(
        sources: [AgentForkSource], directorySource: RoomDirectorySource? = nil,
        prepare: @escaping @MainActor (AgentForkSource) async throws -> AgentForkPreparation,
        fork: @escaping @MainActor (ForkAgentSession) async throws -> Void
    ) {
        self.sources = sources
        self.directorySource = directorySource
        self.prepare = prepare
        self.fork = fork
    }

    public static func orderedSources(panes: [PaneState], focusedPaneID: String?) -> [AgentForkSource] {
        panes.sorted {
            let leftRank = $0.paneId == focusedPaneID ? 0 : ($0.isActive ? 1 : 2)
            let rightRank = $1.paneId == focusedPaneID ? 0 : ($1.isActive ? 1 : 2)
            return leftRank == rightRank ? $0.paneIndex < $1.paneIndex : leftRank < rightRank
        }.compactMap(AgentForkSource.init(pane:)).filter(\.supportsFork)
    }

    func worktreeRequest(
        source: AgentForkSource, preparation: AgentForkPreparation?,
        destination: AgentForkDestination, name: String, allowUncommittedChanges: Bool
    ) throws -> ForkAgentSession.Worktree? {
        guard sources.contains(source) else { throw AgentForkError("Choose a source Agent from this window.") }
        guard destination == .worktree else { return nil }
        guard let preparation, preparation.source == source, let plan = preparation.worktree else {
            throw AgentForkError("Check the selected source before creating a worktree.")
        }
        return try plan.request(name: name, allowUncommittedChanges: allowUncommittedChanges)
    }

    func forkRequest(
        source: AgentForkSource, preparation: AgentForkPreparation?,
        destination: AgentForkDestination = .currentDirectory, name: String, allowUncommittedChanges: Bool, targetProviderID: String?
    ) throws -> ForkAgentSession {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let worktree = try worktreeRequest(
            source: source, preparation: preparation, destination: destination, name: name, allowUncommittedChanges: allowUncommittedChanges
        )
        let targetDirectory: String?
        switch destination {
        case .currentDirectory,
             .worktree:
            targetDirectory = nil
        case let .otherDirectory(directory):
            guard directorySource != nil else {
                throw AgentForkError("Forking into another directory is unavailable on this Host.")
            }
            guard RoomDirectoryPath.isValid(directory) else {
                throw AgentForkError("Choose or enter an absolute Host directory or ~/… without control characters.")
            }
            targetDirectory = directory == source.workingDirectory ? nil : directory
        }
        let sourceSettings = preparation?.source == source ? preparation?.sourceSettings : nil
        let inheritsSource = sourceSettings.map { $0.providerID == targetProviderID } ?? false
        let request = ForkAgentSession(
            source: source,
            windowName: name,
            worktree: worktree,
            workingDirectory: targetDirectory,
            targetProviderID: inheritsSource ? nil : targetProviderID,
            inheritsSourceConfiguration: inheritsSource ? true : nil
        )
        try request.validateName()
        return request
    }
}

@MainActor
public struct AgentForkButton: View {
    let sources: [AgentForkSource]
    let unavailableReason: String?
    let sourceUnavailableReason: String?
    let open: @MainActor () -> Void

    public init(
        sources: [AgentForkSource], unavailableReason: String?, sourceUnavailableReason: String? = nil,
        open: @escaping @MainActor () -> Void
    ) {
        self.sources = sources
        self.unavailableReason = unavailableReason
        self.sourceUnavailableReason = sourceUnavailableReason
        self.open = open
    }

    private var disabledReason: String? {
        unavailableReason ?? (sources.isEmpty ? sourceUnavailableReason ?? "Fork requires a recognized Agent with native session support." : nil)
    }

    #if os(macOS)
        public var contextMenuItem: ContextMenuItem {
            .button(
                title: disabledReason.map { "Fork — \($0)" } ?? "Fork",
                symbol: .arrowTriangleBranch, isEnabled: disabledReason == nil, action: open
            )
        }
    #endif

    public var body: some View {
        Button(action: open) {
            Label("Fork", symbol: .arrowTriangleBranch)
        }
        .disabled(disabledReason != nil)
        .help(disabledReason ?? "Fork this Agent into a new window.")
        .accessibilityHint(disabledReason ?? "Fork this Agent into a new window.")
        .accessibilityIdentifier("agentFork.open")
    }
}

@MainActor
public struct AgentForkPanel: View {
    let configuration: AgentForkConfiguration
    @Environment(\.dismiss) private var dismiss
    @State private var sourceID: String
    @State private var preparation: AgentForkPreparation?
    @State private var forkName = ""
    @State private var destination = AgentForkDestination.currentDirectory
    @State private var draftDirectory = ""
    @State private var targetProviderID: String?
    @State private var acceptsCleanWorktree = false
    @State private var showsDirectoryBrowser = false
    @State private var isCreatingDirectory = false
    @State private var isLoading = false
    @State private var isLaunching = false
    @State private var errorMessage: String?
    @State private var request: ForkAgentSession?

    public init(configuration: AgentForkConfiguration) {
        self.configuration = configuration
        self._sourceID = State(initialValue: configuration.sources.first?.paneID ?? "")
    }

    private var source: AgentForkSource? {
        configuration.sources.first { $0.paneID == sourceID }
    }

    private var title: String {
        switch destination {
        case .currentDirectory:
            "Fork in Current Directory"
        case .otherDirectory:
            "Fork in Other Directory"
        case .worktree:
            "Fork in New Worktree"
        }
    }

    private var canLaunch: Bool {
        guard let source, preparation?.source == source, !isLoading, !isLaunching, !isCreatingDirectory else { return false }
        do {
            _ = try makeRequest()
            return true
        } catch { return false }
    }

    public var body: some View {
        Group {
            #if os(iOS)
                ScrollView {
                    fields.padding(24)
                }
                .scrollDismissesKeyboard(.interactively)
                .safeAreaInset(edge: .bottom) {
                    actions.padding().background(.bar)
                }
            #else
                ViewThatFits(in: .vertical) {
                    fields
                    ScrollView { fields }
                }
                .safeAreaInset(edge: .bottom) {
                    actions.padding(.top, 12).background(.background)
                }
                .padding(24).frame(width: 560)
            #endif
        }
        .interactiveDismissDisabled(isLaunching)
        .accessibilityIdentifier("agentFork.panel")
        .task(id: sourceID) {
            request = nil
            acceptsCleanWorktree = false
            destination = .currentDirectory
            draftDirectory = ""
            showsDirectoryBrowser = false
            isCreatingDirectory = false
            targetProviderID = nil
            preparation = nil
            errorMessage = nil
            guard let source else { return }
            isLoading = true
            defer {
                if sourceID == source.paneID {
                    isLoading = false
                }
            }
            do {
                let prepared = try await configuration.prepare(source)
                try Task.checkCancellation()
                guard prepared.source == source else { throw AgentForkError("The source Agent changed. Reopen Fork for the current Agent.") }
                preparation = prepared
                targetProviderID = prepared.sourceSettings?.providerID
            } catch is CancellationError { return }
            catch {
                guard !Task.isCancelled else { return }
                errorMessage = error.localizedDescription
            }
        }
        .onChange(of: forkName) {
            if request != nil {
                errorMessage = nil
            }
            request = nil
        }
        .onChange(of: acceptsCleanWorktree) { request = nil }
        .onChange(of: destination) {
            errorMessage = nil
            request = nil
        }
        .onChange(of: targetProviderID) { request = nil }
    }

    private var fields: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text(title).font(.headline)
            if configuration.sources.count > 1 {
                Picker("Source Agent", selection: $sourceID) {
                    ForEach(configuration.sources) { source in
                        let agentName = switch source.pluginID {
                        case "codex": "Codex"
                        case "traex": "Traex"
                        case "claude-code": "Claude Code"
                        case "pi": "Pi"
                        case "opencode": "OpenCode"
                        default: source.pluginID
                        }
                        Text("\(agentName) · pane \(source.paneID)").tag(source.paneID)
                    }
                }
                .disabled(isLaunching)
                .accessibilityIdentifier("agentFork.source")
            }
            if let source {
                destinationFields(source)
                Text("Opens a new conversation with the saved history. The original Agent keeps running; no prompt is sent automatically.")
                    .font(.callout)
            }
            providerFields
            VStack(alignment: .leading, spacing: 8) {
                #if os(iOS)
                    Text(destination == .worktree ? "Window / Worktree Name" : "Window Name")
                        .font(.subheadline.weight(.semibold))
                #endif
                TextField("Name", text: $forkName, prompt: destination == .worktree ? Text("Branch name (required)") : Text("Window name (required)"))
                    .disabled(isLaunching)
                    .autocorrectionDisabled()
                #if os(iOS)
                    .textFieldStyle(.roundedBorder)
                    .textInputAutocapitalization(.never)
                #endif
                    .accessibilityLabel("Fork Name")
                    .accessibilityIdentifier("agentFork.name")
                Text(destination == .worktree ? "Used for the window, branch and worktree directory." : "Used for the new window.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if destination == .worktree {
                worktreeFields
            }
            if isLoading || isLaunching {
                ProgressView(isLaunching ? "Creating Fork…" : "Checking source…").controlSize(.small)
            }
            if let errorMessage {
                Text(errorMessage).font(.callout).foregroundStyle(.red).textSelection(.enabled)
            }
        }
    }

    @ViewBuilder
    private func destinationFields(_ source: AgentForkSource) -> some View {
        let directory: String = if case let .otherDirectory(path) = destination {
            path
        } else {
            source.workingDirectory
        }
        Text(directory).font(.callout).foregroundStyle(.secondary).textSelection(.enabled)
        if let directorySource = configuration.directorySource {
            DisclosureGroup("Choose Other Directory", isExpanded: $showsDirectoryBrowser) {
                if showsDirectoryBrowser {
                    VStack(alignment: .leading, spacing: 8) {
                        TextField("Directory on Host", text: $draftDirectory, prompt: Text(source.workingDirectory))
                            .textFieldStyle(.roundedBorder)
                            .autocorrectionDisabled()
                        #if os(iOS)
                            .textInputAutocapitalization(.never)
                        #endif
                            .disabled(isCreatingDirectory)
                            .accessibilityIdentifier("agentFork.directory")
                        RoomDirectoryBrowser(
                            path: Binding(get: { draftDirectory.isEmpty ? directory : draftDirectory }, set: { draftDirectory = $0 }),
                            source: directorySource, isCreatingDirectory: $isCreatingDirectory
                        )
                        Button("Use This Directory") {
                            let path = draftDirectory.isEmpty ? directory : draftDirectory
                            destination = path == source.workingDirectory || path == source.workingDirectory + "/" ? .currentDirectory : .otherDirectory(path)
                            showsDirectoryBrowser = false
                        }
                        .disabled(isCreatingDirectory || !RoomDirectoryPath.isValid(draftDirectory.isEmpty ? directory : draftDirectory))
                        .accessibilityIdentifier("agentFork.confirmDirectory")
                    }
                    .padding(.top, 8)
                }
            }
            .disabled(isLaunching || isCreatingDirectory)
            .accessibilityIdentifier("agentFork.chooseDirectory")
        }
        if case .otherDirectory = destination {
            Button("Use Source Directory") {
                destination = .currentDirectory
                draftDirectory = ""
            }
            .disabled(isLaunching || isCreatingDirectory)
        }
        Toggle("In New Worktree", isOn: Binding(
            get: { destination == .worktree },
            set: { enabled in
                destination = enabled ? .worktree : .currentDirectory
                if enabled {
                    showsDirectoryBrowser = false
                    draftDirectory = ""
                }
            }
        ))
        .disabled(isLaunching || isCreatingDirectory)
        .accessibilityIdentifier("agentFork.worktree")
    }

    @ViewBuilder
    private var providerFields: some View {
        if let preparation, preparation.source == source {
            let settings = preparation.sourceSettings
            let providers = preparation.providers ?? []
            if !providers.isEmpty {
                Picker("Target Provider", selection: $targetProviderID) {
                    ForEach(providers) { provider in
                        Text(provider.name).tag(Optional(provider.id))
                    }
                    if let providerID = settings?.providerID, !providers.contains(where: { $0.id == providerID }) {
                        Text(providerID).tag(Optional(providerID))
                    }
                    Text(settings != nil && settings?.providerID == nil ? "Source CLI configuration" : "Current CLI configuration").tag(String?.none)
                }
                .pickerStyle(.menu)
                .disabled(isLaunching)
                .accessibilityIdentifier("agentFork.provider")
            }
            if let settings, settings.providerID == targetProviderID {
                LabeledContent("Model", value: settings.modelSelection?.model ?? "Source settings")
                LabeledContent("Reasoning Effort", value: settings.modelSelection?.effort ?? "Source settings")
            }
        }
    }

    private var actions: some View {
        HStack {
            Spacer()
            Button("Cancel", role: .cancel) { dismiss() }.disabled(isLaunching)
            Button(request == nil ? "Fork" : "Retry Same Request") { Task { await start() } }
                .buttonStyle(.borderedProminent).disabled(!canLaunch).keyboardShortcut(.defaultAction)
                .accessibilityIdentifier("agentFork.create")
        }
    }

    @ViewBuilder
    private var worktreeFields: some View {
        if let worktree = preparation?.worktree {
            WorktreeReview(
                plan: worktree,
                name: forkName,
                allowUncommittedChanges: $acceptsCleanWorktree,
                acknowledgementIdentifier: "agentFork.allowUncommittedChanges"
            )
            .disabled(isLaunching)
        } else if let reason = preparation?.worktreeUnavailableReason {
            Text("New worktree is unavailable: \(reason)\nYou can still fork in an existing directory.").font(.callout).foregroundStyle(.secondary)
        }
    }

    private func makeRequest() throws -> ForkAgentSession {
        guard let source else { throw AgentForkError("Choose a source Agent.") }
        return try configuration.forkRequest(
            source: source, preparation: preparation, destination: destination, name: forkName,
            allowUncommittedChanges: acceptsCleanWorktree,
            targetProviderID: targetProviderID
        )
    }

    private func start() async {
        guard canLaunch else { return }
        isLaunching = true
        errorMessage = nil
        defer { isLaunching = false }
        do {
            let next = try request ?? makeRequest()
            request = next
            try await configuration.fork(next)
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}
