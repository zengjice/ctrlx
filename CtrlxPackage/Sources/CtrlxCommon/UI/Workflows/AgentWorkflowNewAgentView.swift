import CtrlxNetworking
import SwiftUI

@MainActor
struct AgentWorkflowNewAgentView: View {
    let creation: AgentWorkflowAgentCreation
    let preferredDirectory: String?
    let onCreated: (AgentWorkflowCreatedAgent) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var selectedSession: AgentWorkflowSessionReference?
    @State private var newRoomName: String
    @State private var launching = false

    init(
        creation: AgentWorkflowAgentCreation,
        preferredSession: AgentWorkflowSessionReference? = nil,
        preferredDirectory: String? = nil,
        workflowName: String = "workflow",
        onCreated: @escaping (AgentWorkflowCreatedAgent) -> Void
    ) {
        self.creation = creation
        let trimmedDir = preferredDirectory?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.preferredDirectory = trimmedDir?.isEmpty == false ? trimmedDir : nil
        self.onCreated = onCreated
        self._selectedSession = State(initialValue: preferredSession)
        self._newRoomName = State(initialValue: workflowName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "workflow" : workflowName)
    }

    var body: some View {
        VStack(alignment: .leading) {
            HStack {
                Text("New Agent").font(.headline)
                Spacer()
                Button { dismiss() } label: { Label("Close", symbol: .xmark) }
                    .labelStyle(.iconOnly)
                    .help("Close")
                    .keyboardShortcut(.cancelAction)
                    .disabled(launching)
                    .accessibilityIdentifier("workflow-new-agent-close")
            }.padding([.horizontal, .top])
            Picker("Folder", selection: $selectedSession) {
                Text("New folder session").tag(AgentWorkflowSessionReference?.none)
                ForEach(creation.sessions) { Text($0.name).tag(Optional(AgentWorkflowSessionReference($0.identity))) }
                if let selectedSession, session == nil {
                    Text("Previous folder unavailable · choose a destination").tag(Optional(selectedSession))
                }
            }.padding([.horizontal, .top])
                .disabled(launching)
            if selectedSession == nil {
                TextField("Folder label", text: $newRoomName)
                    .textFieldStyle(.roundedBorder).padding(.horizontal).disabled(launching)
            }
            NewAgentTabPanel(
                configuration: configuration,
                destinationDescription: selectedSession == nil ? "Start a folder session for this Agent" : nil,
                showsHeader: false
            ).id(selectedSession)
        }
        .interactiveDismissDisabled(launching)
    }

    private var configuration: NewAgentTabConfiguration {
        return NewAgentTabConfiguration(
            id: .init(hostID: creation.directorySource.id, sessionName: session?.name ?? newRoomName),
            initialDirectory: preferredDirectory ?? session?.directory ?? "~/", agents: creation.agents,
            directorySource: creation.directorySource,
            unavailableReason: selectedSession != nil && session == nil
                ? "Choose an available folder or New folder session."
                : (session == nil && newRoomName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "Enter a folder label." : nil)
        ) { request in
            launching = true
            defer { launching = false }
            let created = try await creation.launch(session, request)
            onCreated(created)
        }
    }

    private var session: AgentWorkflowAgentCreation.Session? {
        creation.sessions.first { AgentWorkflowSessionReference($0.identity) == selectedSession }
    }
}
