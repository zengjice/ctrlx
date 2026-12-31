import CtrlxServerCore
import AppKit
import CtrlxCommon
import SwiftUI

struct KeyboardShortcutsSettingsView: View {
    @Environment(AppSettings.self) private var settings
    @State private var issue: String?
    @State private var issueAction: MacShortcutAction?
    @State private var showsReset = false

    var body: some View {
        Form {
            Section {
                Text("Click a shortcut, then press the new combination. Changes apply immediately on this Mac, including detached workspaces. Application shortcuts require Command; Escape cancels recording and Delete clears a shortcut.")
                    .font(.callout).foregroundStyle(.secondary)
                Button("Restore All Defaults…") { showsReset = true }
                if let issue, issueAction == nil {
                    Text(issue).foregroundStyle(.red).accessibilityIdentifier("keyboard-shortcut-error")
                }
            }.settingsAnchor(.shortcuts)

            ForEach(MacShortcutGroup.allCases) { group in
                Section(group.rawValue) {
                    ForEach(MacShortcutAction.allCases.filter { $0.group == group }) { action in
                        VStack(alignment: .leading, spacing: 6) {
                            shortcutRow(action)
                            if let issue, issueAction == action {
                                Text(issue).font(.caption).foregroundStyle(.red)
                                    .accessibilityIdentifier("keyboard-shortcut-error-\(action.rawValue)")
                            }
                        }.id(action.rawValue)
                    }
                }
            }

            OrbieShortcutSettingsSection().settingsAnchor(.orbie)

            Section("Standard macOS Shortcuts") {
                LabeledContent("Copy / Paste / Cut", value: "⌘C / ⌘V / ⌘X")
                LabeledContent("Select All / Undo / Redo", value: "⌘A / ⌘Z / ⇧⌘Z")
                LabeledContent("Settings / Quit", value: "⌘, / ⌘Q")
                LabeledContent("Save Markdown or Note", value: "⌘S")
                LabeledContent("Save & Close Note or Prompt", value: "⌘↩")
                LabeledContent("Hide / Minimize / Next Window", value: "⌘H / ⌘M / ⌘`")
                Text("Standard editing and window shortcuts, plus Return and Escape in dialogs, follow macOS. They are reserved and cannot be reassigned here.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .confirmationDialog("Restore all keyboard shortcuts to their defaults?", isPresented: $showsReset) {
            Button("Restore Defaults", role: .destructive) {
                issueAction = nil
                do {
                    try settings.keyboardShortcuts.resetAll()
                    settings.orbieShortcutRaw = nil
                    issue = nil
                } catch { issue = error.localizedDescription }
            }
        }
    }

    private func shortcutRow(_ action: MacShortcutAction) -> some View {
        HStack {
            Text(action.title)
            Spacer()
            KeyboardShortcutRecorder(label: settings.keyboardShortcuts.binding(for: action)?.label, recordingChanged: recordingChanged) { event in
                if let event {
                    guard let binding = MacKeyBinding.capture(event) else {
                        issue = "Use Command with a letter, digit, symbol, Space or arrow key."
                        issueAction = action
                        return
                    }
                    update(binding, for: action)
                } else {
                    update(nil, for: action)
                }
            }
            .frame(width: 160, height: 28)
            .accessibilityLabel("\(action.title) shortcut")
            .accessibilityIdentifier("keyboard-shortcut-\(action.rawValue)")
            Button("Clear") { update(nil, for: action) }
                .disabled(settings.keyboardShortcuts.binding(for: action) == nil)
            Button("Reset") { update(action.defaultBinding, for: action) }
                .disabled(!settings.keyboardShortcuts.isCustomized(action))
        }.controlSize(.small)
    }

    private func recordingChanged(_ value: Bool) {
        settings.keyboardShortcuts.isRecording = value
    }

    private func update(_ binding: MacKeyBinding?, for action: MacShortcutAction) {
        issueAction = action
        if let binding, binding == settings.orbieShortcutRaw.flatMap(OrbieShortcut.init(rawValue:))?.keyBinding {
            issue = "Already assigned to Orbie Global Shortcut. Clear that shortcut first."
            return
        }
        do {
            try settings.keyboardShortcuts.set(binding, for: action)
            issue = nil
        } catch { issue = error.localizedDescription }
    }
}

struct KeyboardShortcutRecorder: NSViewRepresentable {
    let label: String?
    let recordingChanged: (Bool) -> Void
    let captured: (NSEvent?) -> Void

    func makeNSView(context: Context) -> Recorder {
        let button = Recorder()
        button.target = button
        button.action = #selector(Recorder.record)
        button.bezelStyle = .rounded
        return button
    }

    func updateNSView(_ button: Recorder, context: Context) {
        button.valueLabel = label
        button.recordingChanged = recordingChanged
        button.captured = captured
        if !button.recording {
            button.title = label ?? "Record Shortcut…"
        }
    }

    static func dismantleNSView(_ button: Recorder, coordinator: ()) {
        button.stop()
    }

    final class Recorder: NSButton {
        var valueLabel: String?
        var recordingChanged: ((Bool) -> Void)?
        var captured: ((NSEvent?) -> Void)?
        private(set) var recording = false
        private var windowObservers: [NSObjectProtocol] = []
        override var acceptsFirstResponder: Bool {
            true
        }

        @objc
        func record() {
            window?.makeFirstResponder(self)
            recording = true
            recordingChanged?(true)
            title = "Press shortcut…"
        }

        override func keyDown(with event: NSEvent) {
            guard recording else { super.keyDown(with: event)
                return
            }
            if event.keyCode != 53 {
                let clear = event.keyCode == 51 && event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty
                captured?(clear ? nil : event)
            }
            finish()
        }

        override func performKeyEquivalent(with event: NSEvent) -> Bool {
            guard recording else { return super.performKeyEquivalent(with: event) }
            keyDown(with: event)
            return true
        }

        override func resignFirstResponder() -> Bool {
            finish()
            return super.resignFirstResponder()
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            stop()
            guard let window else { return }
            windowObservers = [NSWindow.didResignKeyNotification, NSWindow.willCloseNotification].map { name in
                NotificationCenter.default.addObserver(forName: name, object: window, queue: .main) { [weak self] _ in
                    Task { @MainActor in self?.finish() }
                }
            }
        }

        func stop() {
            finish()
            for observer in windowObservers {
                NotificationCenter.default.removeObserver(observer)
            }
            windowObservers.removeAll()
        }

        func finish() {
            let wasRecording = recording
            recording = false
            if wasRecording {
                recordingChanged?(false)
            }
            title = valueLabel ?? "Record Shortcut…"
        }
    }
}
