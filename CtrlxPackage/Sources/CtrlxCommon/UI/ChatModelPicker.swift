import CtrlxNetworking
import SwiftUI

/// Model changes use the original Agent's guarded operation.
@MainActor
public struct ChatModelPicker: View {
    let instance: AgentWorkflowInstance
    let request: (AgentModelControls) async throws -> AgentModelSnapshot
    @Environment(\.dismiss) private var dismiss
    @State private var snapshot: AgentModelSnapshot?
    @State private var issue: String?
    @State private var changing = false
    @State private var revision = 0

    public init(instance: AgentWorkflowInstance, request: @escaping (AgentModelControls) async throws -> AgentModelSnapshot) {
        self.instance = instance
        self.request = request
    }

    public var body: some View {
        NavigationStack {
            List {
                if let snapshot {
                    if let reason = snapshot.unavailableReason {
                        Text(reason).foregroundStyle(.secondary)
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
                                    choice(.init(model: model.id, effort: effort), title: effort, snapshot: snapshot)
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
                ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() }.disabled(changing) }
                ToolbarItem(placement: .primaryAction) { Button("Refresh") { revision += 1 }.disabled(changing) }
            }
            .task(id: revision) {
                do {
                    let result = try await request(.init(workspacePane: instance.workspacePane, refresh: true))
                    try Task.checkCancellation()
                    snapshot = result
                    issue = nil
                } catch is CancellationError { return }
                catch { issue = error.localizedDescription }
            }
        }
        #if os(macOS)
        .frame(minWidth: 420, minHeight: 440)
        #endif
    }

    private func choice(_ selection: AgentModelSelection, title: String, snapshot: AgentModelSnapshot) -> some View {
        Button {
            changing = true
            Task { @MainActor in
                defer { changing = false }
                do {
                    self.snapshot = try await request(.init(workspacePane: instance.workspacePane, runtimeID: snapshot.runtimeID, selection: selection, expectedSelection: snapshot.selection))
                    issue = nil
                    dismiss()
                } catch { issue = error.localizedDescription }
            }
        } label: {
            HStack {
                Text(title)
                Spacer()
                if snapshot.selection == selection {
                    Symbols.checkmark.image
                }
            }
        }.disabled(changing || snapshot.unavailableReason != nil)
    }
}
