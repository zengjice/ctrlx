#if os(macOS)
    import AppKit
    import Dependencies
    import Foundation
    import Observation
    import SwiftUI

    public struct MacKeyBinding: Codable, Equatable, Sendable {
        public let key: String
        public let modifiers: UInt

        public init(_ key: String, modifiers: NSEvent.ModifierFlags = .command) {
            self.key = key.lowercased()
            var flags = modifiers.intersection([.command, .control, .option, .shift])
            // AppKit includes Shift in the symbol itself (e.g. +); SwiftUI does too.
            if key.count == 1, "~!@#$%^&*()_+{}|:\"<>?".contains(key) {
                flags.remove(.shift)
            }
            self.modifiers = flags.rawValue
        }

        public var flags: NSEvent.ModifierFlags {
            .init(rawValue: modifiers)
        }

        public var isValid: Bool {
            key.count == 1 && !key.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
                && modifiers == flags.intersection([.command, .control, .option, .shift]).rawValue
                && !flags.isEmpty
        }

        public var shortcut: KeyboardShortcut? {
            guard let character = key.first, isValid else { return nil }
            var modifiers: EventModifiers = []
            for (flag, value) in [(NSEvent.ModifierFlags.command, EventModifiers.command), (.control, .control), (.option, .option), (.shift, .shift)] where flags.contains(flag) {
                modifiers.insert(value)
            }
            return KeyboardShortcut(KeyEquivalent(character), modifiers: modifiers)
        }

        public var label: String {
            let name = [" ": "Space", "\u{f700}": "↑", "\u{f701}": "↓", "\u{f702}": "←", "\u{f703}": "→"][key] ?? key.uppercased()
            return [(NSEvent.ModifierFlags.control, "⌃"), (.option, "⌥"), (.shift, "⇧"), (.command, "⌘")]
                .filter { flags.contains($0.0) }.map(\.1).joined() + name
        }

        public static func capture(_ event: NSEvent) -> Self? {
            guard event.type == .keyDown, let key = event.charactersIgnoringModifiers else { return nil }
            let binding = Self(key, modifiers: event.modifierFlags)
            return binding.isValid ? binding : nil
        }

        public func matches(_ event: NSEvent) -> Bool {
            Self.capture(event) == self
        }
    }

    public enum MacShortcutGroup: String, CaseIterable, Identifiable {
        case workbench = "Workbench"
        case navigation = "Rooms & Tabs"
        case browser = "Browser"
        case appearance = "Appearance"
        case orbiePanel = "Orbie Panel"
        public var id: String {
            rawValue
        }
    }

    public enum MacShortcutAction: String, CaseIterable, Identifiable, Sendable {
        case newRoom = "newSession"
        case newTab
        case newTerminal
        case fork
        case newAgentNote
        case showAgentNotes
        case switchRoom = "switchSession"
        case previousRoom = "previousSession"
        case nextRoom = "nextSession"
        case previousTab
        case nextTab
        case tab1
        case tab2
        case tab3
        case tab4
        case tab5
        case tab6
        case tab7
        case tab8
        case tab9
        case closeTab
        case findInFiles
        case voiceInput
        case increaseFont
        case decreaseFont
        case resetFont
        case refresh
        case showStatusBar
        case showRooms = "showSessions"
        case showWorkflows
        case browserAddress
        case browserBack
        case browserForward
        case orbieActions

        public var id: String {
            rawValue
        }

        public static let tabActions: [Self] = [.tab1, .tab2, .tab3, .tab4, .tab5, .tab6, .tab7, .tab8, .tab9]

        public var title: String {
            switch self {
            case .newRoom: "Start in Folder"
            case .newTab: "New Tab…"
            case .newTerminal: "New Terminal Split"
            case .fork: "Fork in Place"
            case .newAgentNote: "New Note"
            case .showAgentNotes: "Show / Hide Notes"
            case .switchRoom: "Switch Room or Folder"
            case .previousRoom: "Previous Room or Folder"
            case .nextRoom: "Next Room or Folder"
            case .previousTab: "Previous Tab"
            case .nextTab: "Next Tab"
            case .tab1,
                 .tab2,
                 .tab3,
                 .tab4,
                 .tab5,
                 .tab6,
                 .tab7,
                 .tab8,
                 .tab9: "Select Tab \(rawValue.suffix(1))"
            case .closeTab: "Close Tab"
            case .findInFiles: "Find in Files"
            case .voiceInput: "Start / Stop Voice Input"
            case .increaseFont: "Increase Font Size"
            case .decreaseFont: "Decrease Font Size"
            case .resetFont: "Reset Font Size"
            case .refresh: "Refresh Rooms / Reload Browser"
            case .showStatusBar: "Show Status Bar"
            case .showRooms: "Show Rooms Window"
            case .showWorkflows: "Show Workflows Window"
            case .browserAddress: "Focus Browser Address"
            case .browserBack: "Browser Back"
            case .browserForward: "Browser Forward"
            case .orbieActions: "Orbie Actions"
            }
        }

        public var group: MacShortcutGroup {
            switch self {
            case .switchRoom,
                 .previousRoom,
                 .nextRoom,
                 .previousTab,
                 .nextTab,
                 .tab1,
                 .tab2,
                 .tab3,
                 .tab4,
                 .tab5,
                 .tab6,
                 .tab7,
                 .tab8,
                 .tab9: .navigation
            case .browserAddress,
                 .browserBack,
                 .browserForward: .browser
            case .increaseFont,
                 .decreaseFont,
                 .resetFont,
                 .showStatusBar: .appearance
            case .orbieActions: .orbiePanel
            default: .workbench
            }
        }

        public var defaultBinding: MacKeyBinding {
            switch self {
            case .newRoom: .init("n", modifiers: [.command, .shift])
            case .newTab: .init("t", modifiers: [.command, .shift])
            case .newTerminal: .init("t")
            case .fork: .init("f")
            case .newAgentNote: .init("n")
            case .showAgentNotes: .init("j")
            case .switchRoom: .init("p")
            case .previousRoom: .init("\u{f700}", modifiers: [.command, .option])
            case .nextRoom: .init("\u{f701}", modifiers: [.command, .option])
            case .previousTab: .init("\u{f702}", modifiers: [.command, .option])
            case .nextTab: .init("\u{f703}", modifiers: [.command, .option])
            case .tab1,
                 .tab2,
                 .tab3,
                 .tab4,
                 .tab5,
                 .tab6,
                 .tab7,
                 .tab8,
                 .tab9: .init(String(rawValue.suffix(1)))
            case .closeTab: .init("w")
            case .findInFiles: .init("f", modifiers: [.command, .shift])
            case .voiceInput: .init("m", modifiers: [.command, .shift])
            case .increaseFont: .init("+")
            case .decreaseFont: .init("-")
            case .resetFont: .init("0")
            case .refresh: .init("r")
            case .showStatusBar: .init("/")
            case .showRooms: .init("p", modifiers: [.command, .option])
            case .showWorkflows: .init("w", modifiers: [.command, .shift])
            case .browserAddress: .init("l")
            case .browserBack: .init("[")
            case .browserForward: .init("]")
            case .orbieActions: .init("k")
            }
        }
    }

    @MainActor @Observable
    final public class MacKeyboardShortcuts {
        private struct Override: Codable { let binding: MacKeyBinding? }
        private static let storageKey = "macKeyboardShortcuts.v1"
        @ObservationIgnored private let preferences: PreferencesService
        private var overrides: [String: Override]
        public var isRecording = false {
            didSet {
                if oldValue != isRecording {
                    onRecordingChanged?(isRecording)
                }
            }
        }

        @ObservationIgnored public var onRecordingChanged: (@MainActor (Bool) -> Void)?
        public var globalBinding: MacKeyBinding?

        public init(preferences: PreferencesService? = nil) {
            @Dependency(PreferencesService.self) var service
            let preferences = preferences ?? service
            self.preferences = preferences
            self.overrides = preferences.data(Self.storageKey).flatMap { try? JSONDecoder().decode([String: Override].self, from: $0) } ?? [:]
        }

        public func binding(for action: MacShortcutAction) -> MacKeyBinding? {
            if let override = overrides[action.rawValue] {
                return override.binding
            }
            let binding = action.defaultBinding
            guard
                globalBinding != binding, !MacShortcutAction.allCases.contains(where: {
                    $0 != action && overrides[$0.rawValue]?.binding == binding
                }) else { return nil }
            return binding
        }

        public func isCustomized(_ action: MacShortcutAction) -> Bool {
            overrides[action.rawValue] != nil
        }

        public func help(_ title: String, for action: MacShortcutAction) -> String {
            binding(for: action).map { "\(title) (\($0.label))" } ?? title
        }

        public func conflict(for binding: MacKeyBinding, excluding action: MacShortcutAction? = nil) -> String? {
            if Self.standardBindings.contains(binding) {
                return "This shortcut is reserved for a standard macOS action."
            }
            if let other = MacShortcutAction.allCases.first(where: { $0 != action && self.binding(for: $0) == binding }) {
                return "Already assigned to \(other.title). Clear that shortcut first."
            }
            return nil
        }

        public func set(_ binding: MacKeyBinding?, for action: MacShortcutAction) throws {
            if let binding {
                guard binding.isValid, binding.flags.contains(.command) else {
                    throw ShortcutError(message: "Use Command with a letter, digit, symbol, Space or arrow key.")
                }
                if let issue = conflict(for: binding, excluding: action) {
                    throw ShortcutError(message: issue)
                }
            }
            var updated = overrides
            updated[action.rawValue] = binding == action.defaultBinding ? nil : Override(binding: binding)
            try save(updated)
        }

        public func resetAll() throws {
            try save([:])
        }

        private func save(_ updated: [String: Override]) throws {
            let data = try JSONEncoder().encode(updated)
            preferences.setData(data, Self.storageKey)
            overrides = updated
        }

        private static let standardBindings: [MacKeyBinding] = [
            .init("c"), .init("v"), .init("x"), .init("a"), .init("z"), .init("z", modifiers: [.command, .shift]),
            .init("s"), .init(","), .init("q"), .init("h"), .init("h", modifiers: [.command, .option]), .init("m"), .init("`"), .init("~"),
            .init("f", modifiers: [.command, .control]),
        ]
    }

    public struct ShortcutError: LocalizedError {
        public let message: String
        public init(message: String) {
            self.message = message
        }

        public var errorDescription: String? {
            message
        }
    }

    public extension EnvironmentValues {
        @Entry var macKeyboardShortcuts: MacKeyboardShortcuts?
    }

    public extension View {
        func macKeyboardShortcut(_ action: MacShortcutAction, settings: MacKeyboardShortcuts? = nil) -> some View {
            modifier(ConfiguredMacShortcut(action: action, settings: settings))
        }

        func macShortcutHelp(_ title: String, action: MacShortcutAction?) -> some View {
            modifier(ConfiguredMacShortcutHelp(title: title, action: action))
        }
    }

    private struct ConfiguredMacShortcutHelp: ViewModifier {
        let title: String
        let action: MacShortcutAction?
        @Environment(\.macKeyboardShortcuts) private var settings

        func body(content: Content) -> some View {
            let help = action.map { action in
                settings?.help(title, for: action) ?? "\(title) (\(action.defaultBinding.label))"
            } ?? title
            content.help(help)
        }
    }

    private struct ConfiguredMacShortcut: ViewModifier {
        let action: MacShortcutAction
        let settings: MacKeyboardShortcuts?
        @Environment(\.macKeyboardShortcuts) private var inherited

        func body(content: Content) -> some View {
            let store = settings ?? inherited
            let binding: MacKeyBinding? = if let store {
                store.isRecording ? nil : store.binding(for: action)
            } else {
                action.defaultBinding
            }
            content.keyboardShortcut(binding?.shortcut)
        }
    }
#endif
