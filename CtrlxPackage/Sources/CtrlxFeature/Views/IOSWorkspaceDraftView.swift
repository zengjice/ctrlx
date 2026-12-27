#if os(iOS)
    import CtrlxCommon
    import Dependencies
    import SwiftUI

    struct IOSWorkspaceDraftView: View {
        let paneID: String
        let hostID: String
        let activeDraftID: UUID?
        @Environment(IOSFileBrowserWorkspaceStore.self) private var workspaces
        @Environment(IOSSettings.self) private var settings
        @State private var selectedDraft: IOSWorkspaceRecoveryDraft?
        @State private var copiedTrigger = 0
        @State private var showsCopied = false

        var body: some View {
            let drafts = workspaces.drafts(paneID: paneID, hostID: hostID).filter { $0.id != activeDraftID }
            if !drafts.isEmpty {
                Menu("Recovered draft") {
                    ForEach(Array(drafts.enumerated()), id: \.element.id) { index, draft in
                        Button("Draft \(index + 1)") { selectedDraft = draft }
                    }
                }
                .padding(8)
                .sheet(item: $selectedDraft) { draft in
                    NavigationStack {
                        VStack(alignment: .leading, spacing: 12) {
                            Text("Saved for this terminal. Copy the text when you are ready to use it.")
                                .foregroundStyle(.secondary)
                            TextEditor(text: Binding(
                                get: { workspaces.recovery.drafts.first { $0.id == draft.id }?.text ?? "" },
                                set: { workspaces.editDraft(draft.id, text: $0) }
                            ))
                            .font(.system(.body, design: .monospaced))
                            HStack {
                                Button("Discard", role: .destructive) {
                                    workspaces.discardDraft(draft.id)
                                    selectedDraft = nil
                                }
                                Spacer()
                                Button(showsCopied ? "Copied" : "Copy") {
                                    @Dependency(ClipboardClient.self) var clipboard
                                    clipboard.setString(workspaces.recovery.drafts.first { $0.id == draft.id }?.text ?? "")
                                    copiedTrigger &+= 1
                                    showsCopied = true
                                }
                                .sensoryFeedback(.success, trigger: copiedTrigger)
                            }
                        }
                        .padding()
                        .navigationTitle("Recovered draft")
                        .toolbar {
                            ToolbarItem(placement: .confirmationAction) {
                                Button("Done") { selectedDraft = nil }
                            }
                        }
                        .task(id: copiedTrigger) {
                            guard copiedTrigger > 0 else { return }
                            try? await Task.sleep(for: .seconds(1.5))
                            if !Task.isCancelled {
                                showsCopied = false
                            }
                        }
                    }
                    .preferredColorScheme(settings.appearanceMode.colorScheme)
                }
            }
        }
    }
#endif
