import CtrlxNetworking
import SwiftUI

/// Model changes use the original Agent's guarded operation.
@MainActor
public struct ChatModelPicker: View {
    let instance: AgentWorkflowInstance
    let modelSwitchHostID: String?
    let request: (AgentModelControls) async throws -> AgentModelSnapshot
    @Environment(\.dismiss) private var dismiss
    @Environment(\.agentModelSwitches) private var modelSwitches
    @State private var snapshot: AgentModelSnapshot?
    @State private var issue: String?
    @State private var changing = false
    @State private var revision = 0
    @State private var hoveredSelection: AgentModelSelection?

    private var isSwitching: Bool {
        changing || modelSwitches?.isSwitching(hostID: modelSwitchHostID, instance: instance) == true
    }

    public init(instance: AgentWorkflowInstance, modelSwitchHostID: String? = nil, request: @escaping (AgentModelControls) async throws -> AgentModelSnapshot) {
        self.instance = instance
        self.modelSwitchHostID = modelSwitchHostID
        self.request = request
    }

    public var body: some View {
        #if os(macOS)
            macPopoverBody
                .task(id: revision) {
                    await loadSnapshot()
                }
        #else
            NavigationStack {
                List {
                    if let snapshot {
                        if let reason = snapshot.unavailableReason {
                            Text(reason).foregroundStyle(.secondary)
                        } else if snapshot.conversationID == nil {
                            Text("The active conversation could not be verified. Refresh before switching models.").foregroundStyle(.secondary)
                        }
                        if let warning = snapshot.catalogWarning {
                            Text(warning).foregroundStyle(.orange)
                        }
                        ForEach(snapshot.models) { model in
                            Section(model.name) {
                                if model.efforts.isEmpty {
                                    choice(.init(model: model.id, effort: nil), title: model.name, snapshot: snapshot)
                                } else {
                                    ForEach(model.efforts, id: \.self) { effort in
                                        choice(.init(model: model.id, effort: effort), title: effort.capitalized, snapshot: snapshot)
                                    }
                                }
                            }
                        }
                    } else if issue == nil {
                        ProgressView("Reading Agent model…")
                    }
                    if let issue {
                        Text(issue).foregroundStyle(.red).textSelection(.enabled)
                    }
                }
                .navigationTitle("Model and Reasoning")
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() }.disabled(isSwitching) }
                    ToolbarItem(placement: .primaryAction) { Button("Refresh") { revision += 1 }.disabled(isSwitching) }
                }
                .task(id: revision) {
                    await loadSnapshot()
                }
            }
        #endif
    }

    #if os(macOS)
        private var macPopoverBody: some View {
            VStack(spacing: 0) {
                HStack(spacing: 8) {
                    Text("Model and Reasoning")
                        .font(.headline)
                        .lineLimit(1)
                        .accessibilityIdentifier("chat-model-picker-title")
                    Spacer(minLength: 8)
                    Button("Refresh") { revision += 1 }
                        .buttonStyle(.borderless)
                        .disabled(isSwitching)
                        .accessibilityIdentifier("chat-model-picker-refresh")
                    Button("Done") { dismiss() }
                        .buttonStyle(.borderless)
                        .disabled(isSwitching)
                        .accessibilityIdentifier("chat-model-picker-done")
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)

                Divider()

                if snapshot == nil, issue == nil {
                    ProgressView("Reading Agent model…")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .padding(20)
                } else {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 14) {
                            if let snapshot {
                                if let reason = snapshot.unavailableReason {
                                    Text(reason)
                                        .font(.callout)
                                        .foregroundStyle(.secondary)
                                        .fixedSize(horizontal: false, vertical: true)
                                        .padding(.horizontal, 4)
                                } else if snapshot.conversationID == nil {
                                    Text("The active conversation could not be verified. Refresh before switching models.")
                                        .font(.callout)
                                        .foregroundStyle(.secondary)
                                        .fixedSize(horizontal: false, vertical: true)
                                        .padding(.horizontal, 4)
                                }
                                if let warning = snapshot.catalogWarning {
                                    Text(warning)
                                        .font(.callout)
                                        .foregroundStyle(.orange)
                                        .fixedSize(horizontal: false, vertical: true)
                                        .padding(.horizontal, 4)
                                }
                                ForEach(snapshot.models) { model in
                                    VStack(alignment: .leading, spacing: 4) {
                                        Text(model.name)
                                            .font(.subheadline.weight(.semibold))
                                            .foregroundStyle(.secondary)
                                            .lineLimit(2)
                                            .fixedSize(horizontal: false, vertical: true)
                                            .padding(.horizontal, 8)
                                            .padding(.bottom, 2)
                                            .accessibilityIdentifier("chat-model-section-\(model.id)")

                                        VStack(spacing: 2) {
                                            if model.efforts.isEmpty {
                                                macChoice(.init(model: model.id, effort: nil), title: model.name, snapshot: snapshot)
                                            } else {
                                                ForEach(model.efforts, id: \.self) { effort in
                                                    macChoice(.init(model: model.id, effort: effort), title: effort.capitalized, snapshot: snapshot)
                                                }
                                            }
                                        }
                                    }
                                }
                            }
                            if let issue {
                                Text(issue)
                                    .font(.callout)
                                    .foregroundStyle(.red)
                                    .textSelection(.enabled)
                                    .fixedSize(horizontal: false, vertical: true)
                                    .padding(.horizontal, 4)
                            }
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 12)
                    }
                }
            }
        }

        private func macChoice(_ selection: AgentModelSelection, title: String, snapshot: AgentModelSnapshot) -> some View {
            let selected = snapshot.selection == selection
            let disabled = isSwitching || snapshot.unavailableReason != nil || snapshot.conversationID == nil
            let hovered = hoveredSelection == selection && !disabled
            return Button {
                select(selection, snapshot: snapshot)
            } label: {
                HStack(spacing: 8) {
                    Text(title)
                        .font(.body)
                        .foregroundStyle(disabled ? .secondary : .primary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Spacer(minLength: 8)
                    if selected {
                        Symbols.checkmark.image
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(Color.accentColor)
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    selected
                        ? Color.accentColor.opacity(0.12)
                        : hovered ? Color.primary.opacity(0.06) : Color.clear,
                    in: RoundedRectangle(cornerRadius: 7)
                )
                .contentShape(RoundedRectangle(cornerRadius: 7))
            }
            .buttonStyle(.plain)
            .disabled(disabled)
            .onHover { isHovering in
                if isHovering {
                    hoveredSelection = selection
                } else if hoveredSelection == selection {
                    hoveredSelection = nil
                }
            }
            .accessibilityIdentifier("chat-model-choice-\(selection.model)-\(selection.effort ?? "default")")
        }
    #endif

    private func loadSnapshot() async {
        do {
            let result = try await request(.init(workspacePane: instance.workspacePane, refresh: true))
            try Task.checkCancellation()
            snapshot = result
            issue = nil
        } catch is CancellationError {
            return
        } catch {
            issue = error.localizedDescription
        }
    }

    private func select(_ selection: AgentModelSelection, snapshot: AgentModelSnapshot) {
        guard let expectedConversationID = snapshot.conversationID else {
            issue = "The active conversation could not be verified. Refresh before switching models."
            return
        }
        changing = true
        Task { @MainActor in
            defer { changing = false }
            do {
                self.snapshot = try await request(.init(
                    workspacePane: instance.workspacePane,
                    runtimeID: snapshot.runtimeID,
                    selection: selection,
                    expectedSelection: snapshot.selection,
                    expectedConversationID: expectedConversationID
                ))
                issue = nil
                dismiss()
            } catch { issue = error.localizedDescription }
        }
    }

    private func choice(_ selection: AgentModelSelection, title: String, snapshot: AgentModelSnapshot) -> some View {
        Button {
            select(selection, snapshot: snapshot)
        } label: {
            HStack {
                Text(title)
                Spacer()
                if snapshot.selection == selection {
                    Symbols.checkmark.image
                }
            }
        }.disabled(isSwitching || snapshot.unavailableReason != nil || snapshot.conversationID == nil)
    }
}
