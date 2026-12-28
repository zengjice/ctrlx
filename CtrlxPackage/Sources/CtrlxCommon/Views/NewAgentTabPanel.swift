import CtrlxNetworking
import SwiftUI

/// Captured when opening the menu. A later selection change must never reroute
/// a typed path or a launch to a different Host/session.
@MainActor
public struct NewAgentTabConfiguration: Identifiable {
    public struct Destination: Hashable, Sendable {
        public let hostID: String?
        public let sessionName: String

        public init(hostID: String?, sessionName: String) {
            self.hostID = hostID
            self.sessionName = sessionName
        }
    }

    public nonisolated let id: Destination
    let initialDirectory: String
    let agents: [RoomLaunchAgent]
    let directorySource: RoomDirectorySource
    let unavailableReason: String?
    let allowsDirectorySelection: Bool
    let start: @MainActor (CreateTmuxWindow) async throws -> Void

    public init(
        id: Destination, initialDirectory: String, agents: [RoomLaunchAgent],
        directorySource: RoomDirectorySource, unavailableReason: String?, allowsDirectorySelection: Bool = true,
        start: @escaping @MainActor (CreateTmuxWindow) async throws -> Void
    ) {
        self.id = id
        self.initialDirectory = initialDirectory
        self.agents = agents
        self.directorySource = directorySource
        self.unavailableReason = unavailableReason
        self.allowsDirectorySelection = allowsDirectorySelection
        self.start = start
    }

    var orderedAgents: [RoomLaunchAgent] {
        agents.sorted {
            if ($0.id == AgentLaunchDefaults.pluginID) != ($1.id == AgentLaunchDefaults.pluginID) {
                return $0.id == AgentLaunchDefaults.pluginID
            }
            return $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
    }

    func request(pluginID: String, directory: String, providerID: String?) throws -> CreateTmuxWindow {
        if let unavailableReason {
            throw LaunchError(unavailableReason)
        }
        guard let agent = agents.first(where: { $0.id == pluginID }) else {
            throw LaunchError("This agent is no longer available on the selected Host.")
        }
        guard RoomDirectoryPath.isValid(directory) else {
            throw LaunchError("Choose an absolute directory or ~/… on the Host.")
        }
        return CreateTmuxWindow(
            sessionName: id.sessionName,
            workingDirectory: directory,
            pluginID: pluginID,
            providerID: agent.providerID(for: providerID)
        )
    }

    public struct LaunchError: LocalizedError {
        let message: String
        public init(_ message: String) {
            self.message = message
        }

        public var errorDescription: String? {
            message
        }
    }
}

@MainActor
public struct NewAgentTabPanel: View {
    let configuration: NewAgentTabConfiguration
    let destinationDescription: String?
    let showsHeader: Bool
    let title: LocalizedStringKey
    @Environment(\.dismiss) private var dismiss
    @State private var launchingPluginID: String?
    @State private var errorMessage: String?

    public init(configuration: NewAgentTabConfiguration, destinationDescription: String? = nil, showsHeader: Bool = true, title: LocalizedStringKey = "New Agent") {
        self.configuration = configuration
        self.destinationDescription = destinationDescription
        self.showsHeader = showsHeader
        self.title = title
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if showsHeader {
                HStack {
                    Text(title).font(.headline)
                    Spacer()
                    Button("Close") { dismiss() }
                        .disabled(launchingPluginID != nil)
                }
            }
            Text(destinationDescription ?? "New tab in \(configuration.id.sessionName)")
                .font(.caption).foregroundStyle(.secondary)
            if let reason = configuration.unavailableReason {
                Text(reason).foregroundStyle(.secondary)
            } else if configuration.agents.isEmpty {
                Text("No agents available from this Host. Check Settings → Agents on the Host.")
                    .foregroundStyle(.secondary)
            }
            ScrollView {
                LazyVStack(spacing: 12) {
                    ForEach(configuration.orderedAgents) { agent in
                        AgentTabLaunchCard(
                            agent: agent,
                            initialDirectory: configuration.initialDirectory,
                            allowsDirectorySelection: configuration.allowsDirectorySelection,
                            directorySource: configuration.directorySource,
                            isDisabled: launchingPluginID != nil || configuration.unavailableReason != nil,
                            isLaunching: launchingPluginID == agent.id,
                            onStart: { directory, providerID in
                                start(pluginID: agent.id, directory: directory, providerID: providerID)
                            }
                        )
                    }
                }
            }
            #if os(macOS)
            .frame(minHeight: 280, idealHeight: 420, maxHeight: 440)
            #endif
            if let errorMessage {
                Text(errorMessage).font(.callout).foregroundStyle(.red)
                    .textSelection(.enabled)
            }
        }
        .padding()
        #if os(macOS)
            .frame(minWidth: 440, idealWidth: 480)
        #endif
            .interactiveDismissDisabled(launchingPluginID != nil)
            .accessibilityIdentifier("new-agent-tab-panel")
    }

    private func start(pluginID: String, directory: String, providerID: String?) {
        guard launchingPluginID == nil else { return }
        launchingPluginID = pluginID
        errorMessage = nil
        Task {
            defer { launchingPluginID = nil }
            do {
                let request = try configuration.request(pluginID: pluginID, directory: directory, providerID: providerID)
                try await configuration.start(request)
                dismiss()
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }
}

/// Each supported agent gets its own editable draft; switching/expanding a
/// card cannot overwrite another card's path. Directory browsing is opt-in.
@MainActor
private struct AgentTabLaunchCard: View {
    let agent: RoomLaunchAgent
    let allowsDirectorySelection: Bool
    let directorySource: RoomDirectorySource
    let isDisabled: Bool
    let isLaunching: Bool
    let onStart: (String, String?) -> Void
    @State private var directory: String
    @State private var providerID: String?
    @State private var showsDirectories = false
    @State private var includeHidden: Bool
    @State private var isCreatingDirectory = false

    init(
        agent: RoomLaunchAgent,
        initialDirectory: String,
        allowsDirectorySelection: Bool,
        directorySource: RoomDirectorySource,
        isDisabled: Bool,
        isLaunching: Bool,
        onStart: @escaping (String, String?) -> Void
    ) {
        self.agent = agent
        self.allowsDirectorySelection = allowsDirectorySelection
        self.directorySource = directorySource
        self.isDisabled = isDisabled
        self.isLaunching = isLaunching
        self.onStart = onStart
        // Seed a user-owned draft once, not a binding to a moving terminal cwd.
        _directory = State(initialValue: initialDirectory)
        _providerID = State(initialValue: nil)
        _includeHidden = State(initialValue: FileOpeningPreferences.currentShowHiddenFilesByDefault())
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label(agent.name, symbol: .sparkles).font(.headline)
            if allowsDirectorySelection {
                TextField("Directory on Host", text: $directory)
                    .textFieldStyle(.roundedBorder)
                    .autocorrectionDisabled()
                #if os(iOS)
                    .textInputAutocapitalization(.never)
                #endif
                    .accessibilityLabel("\(agent.name) directory on Host")
                    .accessibilityIdentifier("new-agent-directory-\(agent.id)")
            } else {
                Text(directory).font(.callout).foregroundStyle(.secondary).textSelection(.enabled)
            }
            if !agent.providers.isEmpty {
                AgentLaunchProviderPicker(agent: agent, selection: $providerID)
                    .accessibilityIdentifier("new-agent-provider-\(agent.id)")
            }
            if allowsDirectorySelection {
                DisclosureGroup("Choose Directory…", isExpanded: $showsDirectories) {
                    if showsDirectories {
                        RoomDirectoryBrowser(
                            path: $directory,
                            source: directorySource,
                            includeHidden: $includeHidden,
                            isCreatingDirectory: $isCreatingDirectory
                        )
                        .padding(.top, 8)
                    }
                }
                .accessibilityIdentifier("new-agent-choose-directory-\(agent.id)")
            }
            HStack {
                Spacer()
                if isLaunching {
                    ProgressView().controlSize(.small)
                }
                Button("Start \(agent.name)") {
                    guard !isCreatingDirectory else { return }
                    onStart(directory, providerID)
                }
                .buttonStyle(.borderedProminent)
                .disabled(!RoomDirectoryPath.isValid(directory))
                .accessibilityIdentifier("new-agent-start-\(agent.id)")
            }
        }
        .padding(12)
        .background(.quaternary, in: .rect(cornerRadius: 10))
        .disabled(isDisabled || isCreatingDirectory)
        .accessibilityIdentifier("new-agent-card-\(agent.id)")
    }
}
