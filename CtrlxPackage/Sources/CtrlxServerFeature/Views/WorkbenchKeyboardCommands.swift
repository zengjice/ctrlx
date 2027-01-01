import AppKit
import CtrlxCommon
import CtrlxServerCore
import CtrlxServerWorkflows
import SwiftUI

/// Standard menu routing keeps shortcuts in the active workbench scene.
public struct WorkbenchKeyboardCommands: Commands {
    private let settings: AppSettings
    private let openRooms: (@MainActor () -> Void)?
    private let openWorkflows: (@MainActor () -> Void)?
    private let openStandaloneWorkflows: (@MainActor () -> Void)?
    @FocusedValue(\.workbenchMenuActions) private var actions
    @Environment(\.openWindow) private var openWindow

    public init(
        settings: AppSettings,
        openRooms: (@MainActor () -> Void)? = nil,
        openWorkflows: (@MainActor () -> Void)? = nil,
        openStandaloneWorkflows: (@MainActor () -> Void)? = nil
    ) {
        self.settings = settings
        self.openRooms = openRooms
        self.openWorkflows = openWorkflows
        self.openStandaloneWorkflows = openStandaloneWorkflows
    }

    public var body: some Commands {
        CommandGroup(replacing: .newItem) {
            Button("Start in Folder…") { actions?.newLocalRoom?() }
                .macKeyboardShortcut(.newRoom, settings: settings.keyboardShortcuts)
                .disabled(actions?.newLocalRoom == nil)
            Button("New Tab…") { actions?.newTab?() }
                .macKeyboardShortcut(.newTab, settings: settings.keyboardShortcuts)
                .disabled(actions?.newTab == nil)
            Button("New Terminal Split") { actions?.newTerminal?() }
                .macKeyboardShortcut(.newTerminal, settings: settings.keyboardShortcuts)
                .disabled(actions?.newTerminal == nil)
                .help("Open a terminal below the focused pane (1:5)")
            Button("Fork in Place") { actions?.fork?() }
                .macKeyboardShortcut(.fork, settings: settings.keyboardShortcuts)
                .disabled(actions?.fork == nil)
                .help(
                    settings.openQuickForkInSplit
                        ? "Fork beside the source terminal with the same configuration"
                        : "Fork into a new tab with the same configuration"
                )
            Divider()
            Button("New Note") { actions?.newAgentNote?() }
                .macKeyboardShortcut(.newAgentNote, settings: settings.keyboardShortcuts)
                .disabled(actions?.newAgentNote == nil)
            Button("Show / Hide Notes") { actions?.showAgentNotes?() }
                .macKeyboardShortcut(.showAgentNotes, settings: settings.keyboardShortcuts)
                .disabled(actions?.showAgentNotes == nil)
        }
        CommandGroup(before: .windowList) {
            Button("Show Rooms") {
                if let openRooms {
                    openRooms()
                } else {
                    NSApp.setActivationPolicy(.regular)
                    openWindow(id: "panes")
                    MenuBarExtraView.bringAppToFront()
                }
            }
            .macKeyboardShortcut(.showRooms, settings: settings.keyboardShortcuts)
            Button("Workflows") {
                if let show = actions?.showWorkflows {
                    show()
                } else {
                    openWorkflows?()
                }
            }
            .macKeyboardShortcut(.showWorkflows, settings: settings.keyboardShortcuts)
            .disabled(actions?.showWorkflows == nil && openWorkflows == nil)
            Button("Open Workflows in New Window") {
                if let openStandaloneWorkflows {
                    openStandaloneWorkflows()
                } else {
                    NSApp.setActivationPolicy(.regular)
                    openWindow(id: "workflows")
                    MenuBarExtraView.bringAppToFront()
                }
            }
            Divider()
            Button("Switch Room or Folder…") { actions?.switchRoom?() }
                .macKeyboardShortcut(.switchRoom, settings: settings.keyboardShortcuts)
                .disabled(actions?.switchRoom == nil)
            Button("Previous Room or Folder") { actions?.selectPreviousRoom?() }
                .macKeyboardShortcut(.previousRoom, settings: settings.keyboardShortcuts)
                .disabled(actions?.selectPreviousRoom == nil)
            Button("Next Room or Folder") { actions?.selectNextRoom?() }
                .macKeyboardShortcut(.nextRoom, settings: settings.keyboardShortcuts)
                .disabled(actions?.selectNextRoom == nil)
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
                .disabled(actions?.allowsRoomContentActions != true)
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
            Button(actions?.reloadsBrowser == true ? "Reload Page" : "Refresh Rooms") {
                if let window = NSApp.keyWindow, BrowserKeyboardShortcut.reload(in: window) {
                    return
                }
                NotificationCenter.default.post(name: .refreshPaneList, object: nil)
            }
            .macKeyboardShortcut(.refresh, settings: settings.keyboardShortcuts)
            .disabled(actions?.allowsRoomContentActions != true)
            Divider()
            Toggle("Show Status Bar", isOn: Bindable(settings).showStatusBar)
                .macKeyboardShortcut(.showStatusBar, settings: settings.keyboardShortcuts)
        }
    }
}
