import AppKit
import Carbon
import CtrlxCommon
import CtrlxServerCore

extension OrbieShortcut {
    package var keyBinding: MacKeyBinding {
        var flags: NSEvent.ModifierFlags = []
        for (carbon, flag) in [(controlKey, NSEvent.ModifierFlags.control), (optionKey, .option), (shiftKey, .shift), (cmdKey, .command)] where modifiers & UInt32(carbon) != 0 {
            flags.insert(flag)
        }
        return MacKeyBinding(keyLabel == "Space" ? " " : keyLabel, modifiers: flags)
    }
}

public extension AppSettings {
    var keyboardShortcuts: MacKeyboardShortcuts {
        if let existing = keyboardShortcutsStorage as? MacKeyboardShortcuts {
            return existing
        }
        let store = MacKeyboardShortcuts(preferences: preferences)
        store.globalBinding = orbieShortcutRaw.flatMap(OrbieShortcut.init(rawValue:))?.keyBinding
        store.onRecordingChanged = { [weak self] isRecording in
            self?.isRecordingKeyboardShortcut = isRecording
        }
        onOrbieShortcutRawChanged = { [weak store] raw in
            store?.globalBinding = raw.flatMap(OrbieShortcut.init(rawValue:))?.keyBinding
        }
        keyboardShortcutsStorage = store
        return store
    }
}
