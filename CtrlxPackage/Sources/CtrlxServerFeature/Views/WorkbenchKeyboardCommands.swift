import CtrlxCommon
import SwiftUI

/// Standard menu routing keeps shortcuts in the active workbench scene.
public struct WorkbenchKeyboardCommands: Commands {
    private let settings: AppSettings
    @FocusedValue(\.workbenchMenuActions) private var actions

    public init(settings: AppSettings) {
        self.settings = settings
    }

    public var body: some Commands {
        CommandGroup(replacing: .newItem) {
            Button("New Session") { actions?.newLocalSession?() }
                .macKeyboardShortcut(.newSession, settings: settings.keyboardShortcuts)
                .disabled(actions?.newLocalSession == nil)
            Button("New Terminal") { actions?.newTerminal?() }
                .macKeyboardShortcut(.newTerminal, settings: settings.keyboardShortcuts)
                .disabled(actions?.newTerminal == nil)
                .help("Open a terminal below the focused pane (1:5)")
            Button("Fork in Place") { actions?.fork?() }
                .macKeyboardShortcut(.fork, settings: settings.keyboardShortcuts)
                .disabled(actions?.fork == nil)
                .help("Fork beside the source terminal with the same configuration")
            Divider()
            Button("New Agent Note") { actions?.newAgentNote?() }
                .macKeyboardShortcut(.newAgentNote, settings: settings.keyboardShortcuts)
                .disabled(actions?.newAgentNote == nil)
            Button("Show Agent Notes") { actions?.showAgentNotes?() }
                .macKeyboardShortcut(.showAgentNotes, settings: settings.keyboardShortcuts)
                .disabled(actions?.showAgentNotes == nil)
        }
        CommandGroup(before: .windowList) {
            Button("Switch Session…") { actions?.switchSession?() }
                .macKeyboardShortcut(.switchSession, settings: settings.keyboardShortcuts)
                .disabled(actions?.switchSession == nil)
            Button("Previous Session") { actions?.selectPreviousSession?() }
                .macKeyboardShortcut(.previousSession, settings: settings.keyboardShortcuts)
                .disabled(actions?.selectPreviousSession == nil)
            Button("Next Session") { actions?.selectNextSession?() }
                .macKeyboardShortcut(.nextSession, settings: settings.keyboardShortcuts)
                .disabled(actions?.selectNextSession == nil)
            Divider()
            Button("Previous Tab") { actions?.selectPreviousTab() }
                .macKeyboardShortcut(.previousTab, settings: settings.keyboardShortcuts)
                .disabled(actions?.canSelectAdjacentTab != true)
            Button("Next Tab") { actions?.selectNextTab() }
                .macKeyboardShortcut(.nextTab, settings: settings.keyboardShortcuts)
                .disabled(actions?.canSelectAdjacentTab != true)
            Menu("Select Tab") {
                ForEach(0..<9, id: \.self) { index in
                    Button("Tab \(index + 1)") { actions?.selectTabAtIndex(index) }
                        .macKeyboardShortcut(MacShortcutAction.tabActions[index], settings: settings.keyboardShortcuts)
                        .disabled(index >= (actions?.tabCount ?? 0))
                }
            }
            .disabled((actions?.tabCount ?? 0) == 0)
            Divider()
        }
        CommandGroup(after: .textEditing) {
            Button("Find in Files…") { actions?.openContentSearch() }
                .macKeyboardShortcut(.findInFiles, settings: settings.keyboardShortcuts)
                .disabled(actions == nil)
            Button("Start / Stop Voice Input") { actions?.toggleVoiceInput?() }
                .macKeyboardShortcut(.voiceInput, settings: settings.keyboardShortcuts)
                .disabled(actions?.toggleVoiceInput == nil)
        }
        CommandGroup(replacing: .toolbar) {
            Button("Increase Font Size") { settings.increaseFontSize() }
                .macKeyboardShortcut(.increaseFont, settings: settings.keyboardShortcuts)
            Button("Decrease Font Size") { settings.decreaseFontSize() }
                .macKeyboardShortcut(.decreaseFont, settings: settings.keyboardShortcuts)
            Button("Reset Font Size") { settings.resetFontSize() }
                .macKeyboardShortcut(.resetFont, settings: settings.keyboardShortcuts)
            Divider()
            Button("Refresh Sessions") {
                NotificationCenter.default.post(name: .refreshPaneList, object: nil)
            }
            .macKeyboardShortcut(.refresh, settings: settings.keyboardShortcuts)
            Divider()
            Toggle("Show Status Bar", isOn: Bindable(settings).showStatusBar)
                .macKeyboardShortcut(.showStatusBar, settings: settings.keyboardShortcuts)
        }
    }
}
