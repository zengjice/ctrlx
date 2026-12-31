import CtrlxServerWorkflows
import CtrlxCommon
import CtrlxNetworking
import SwiftUI

/// The same tab actions are available in main and detached workbenches.
struct WorkbenchTabToolbar: View {
    let files: [FileBrowserTab]
    let browsers: [BrowserTab]
    let creationItems: [NewTabMenuItem]
    let fork: AgentForkButton
    let isConnected: Bool
    let showsTerminal: Bool
    var canFit = true
    var sourceIsAgent = false
    var revealSource: (() -> Void)?
    var notesBadge: RoomNotesBadge?
    var notesBadgeProvider: (() -> RoomNotesBadge?)?
    var showNotes: ((Bool) -> Void)?
    var archivedAgentsCount: Int?
    var archivedAgentsCountProvider: (() -> Int?)?
    var showArchivedAgents: (() -> Void)?
    var showsTabLifecycleActions = false
    let select: (TabDragPayload) -> Void
    let fit: () -> Void
    let close: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            if let revealSource {
                Button(action: revealSource) {
                    Label(sourceIsAgent ? "Go to Agent Tab" : "Go to Terminal Tab", symbol: sourceIsAgent ? .sparkles : .terminal)
                }
                .help("Return to this tab's source terminal")
            }
            ObservationScope {
                RoomNotesButton(badge: notesBadgeProvider?() ?? notesBadge) { showNotes?(false) }
                    .disabled(showNotes == nil)
                    .macShortcutHelp("Show this Room's notes", action: .showAgentNotes)
                    .accessibilityIdentifier("agent-notes-open")
            }
            NewRoomNoteButton { showNotes?(true) }
                .disabled(showNotes == nil)
                .macShortcutHelp("New Note", action: .newAgentNote)
                .accessibilityIdentifier("agent-notes-new")
            ObservationScope {
                ArchivedAgentsButton(count: archivedAgentsCountProvider?() ?? archivedAgentsCount) { showArchivedAgents?() }
                    .disabled(showArchivedAgents == nil)
                    .help("Show this Room's archived Agent tabs")
                    .accessibilityIdentifier("archived-agents-open")
            }
            Divider()
                .frame(height: 14)
                .accessibilityHidden(true)
            Group {
                if files.count > 1 {
                    Menu {
                        ForEach(files) { tab in
                            Button(tab.title) { select(.file(tab.id)) }
                        }
                    } label: { Label("Open Files", symbol: .folder) }
                } else {
                    Button {
                        if let tab = files.first {
                            select(.file(tab.id))
                        }
                    } label: { Label("Open Files", symbol: .folder) }
                }
            }
            .disabled(files.isEmpty)
            .help("Choose an existing Files tab")
            .accessibilityIdentifier("workbench-open-files")

            resourceMenu(simulator: false)
            resourceMenu(simulator: true)
            Divider()
                .frame(height: 14)
                .accessibilityHidden(true)

            if showsTabLifecycleActions {
                Menu {
                    ForEach(creationItems) { item in
                        Button(action: item.action) {
                            Label { Text(item.title) } icon: { item.image }
                        }
                        .disabled(!item.isEnabled)
                    }
                    Button { showNotes?(true) } label: { Label("New Note", symbol: .noteText) }
                        .disabled(showNotes == nil)
                        .macShortcutHelp("New Note", action: .newAgentNote)
                        .accessibilityIdentifier("workbench-new-note")
                } label: { Label("New Tab", symbol: .plus) }
                    .macShortcutHelp("Create an Agent, Terminal, resource tab or note", action: .newTab)
                    .accessibilityIdentifier("workbench-new-tab")
            }

            fork.disabled(!showsTerminal)
            TerminalFitButton(action: fit).disabled(!showsTerminal || !canFit)
            if showsTabLifecycleActions {
                Button(role: .destructive, action: close) {
                    Label("Close Tab", symbol: .xmark)
                }
                .help("Close the selected tab")
                .accessibilityIdentifier("workbench-close-tab")
            }
        }
        .labelStyle(.iconOnly)
        .disabled(!isConnected)
    }

    private func resourceMenu(simulator: Bool) -> some View {
        let tabs = browsers.filter { $0.isSimulator == simulator }
        return Group {
            if tabs.count > 1 {
                Menu {
                    ForEach(tabs) { tab in
                        Button(tab.tabLabel) { select(.browser(tab.id)) }
                    }
                } label: {
                    Label(simulator ? "Open iOS Simulator" : "Open Browser", symbol: simulator ? .iphone : .globe)
                }
            } else {
                Button {
                    if let tab = tabs.first {
                        select(.browser(tab.id))
                    }
                } label: {
                    Label(simulator ? "Open iOS Simulator" : "Open Browser", symbol: simulator ? .iphone : .globe)
                }
            }
        }
        .disabled(tabs.isEmpty)
        .help(simulator ? "Choose an existing iOS Simulator tab" : "Choose an existing Browser tab")
        .accessibilityIdentifier(simulator ? "workbench-open-simulator" : "workbench-open-browser")
    }
}
