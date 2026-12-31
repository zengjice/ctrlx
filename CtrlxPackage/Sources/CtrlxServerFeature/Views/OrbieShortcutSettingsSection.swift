import CtrlxServerCore
import CtrlxServerRuntime
import AppKit
import CtrlxCommon
import SwiftUI

struct OrbieShortcutSettingsSection: View {
    @Environment(AppSettings.self) private var settings
    @Environment(AppCoordinator.self) private var coordinator
    @Environment(\.openWindow) private var openWindow
    @State private var issue: String?

    var body: some View {
        Section("Orbie") {
            HStack {
                Text("Global shortcut")
                Spacer()
                KeyboardShortcutRecorder(label: settings.orbieShortcutRaw.flatMap(OrbieShortcut.init(rawValue:))?.label, recordingChanged: { settings.keyboardShortcuts.isRecording = $0 }) { event in
                    guard let event else {
                        settings.orbieShortcutRaw = nil
                        issue = nil
                        return
                    }
                    guard let shortcut = OrbieShortcut.capture(event) else {
                        issue = "Choose a letter, digit or Space with at least one modifier."
                        return
                    }
                    if let conflict = settings.keyboardShortcuts.conflict(for: shortcut.keyBinding) {
                        issue = conflict
                        return
                    }
                    settings.orbieShortcutRaw = shortcut.rawValue
                    issue = nil
                }
                .frame(width: 200, height: 28)
                .accessibilityIdentifier("orbie-shortcut-recorder")
                Button("Clear") { settings.orbieShortcutRaw = nil }.disabled(settings.orbieShortcutRaw == nil)
            }
            Text("Use at least one modifier (Command, Control, Option or Shift) with a letter, digit or Space. No shortcut is assigned initially. Enable Orbie on this Mac to register it.")
                .font(.caption).foregroundStyle(.secondary)
            if let issue = coordinator.orbiePanel.shortcutIssue {
                Text(issue).foregroundStyle(.red)
            }
            if let issue {
                Text(issue).foregroundStyle(.red)
            }
            Button("Open Orbie") { coordinator.presentOrbiePanel(openWindow: openWindow) }
        }
    }
}
