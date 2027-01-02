import CtrlxNetworking
import Foundation

/// Active sticky modifier state managed by the iOS terminal shortcut accessory.
public struct TerminalModifierState: Equatable, Hashable, Sendable {
    public var control: Bool
    public var alt: Bool

    public init(control: Bool = false, alt: Bool = false) {
        self.control = control
        self.alt = alt
    }

    public var isActive: Bool {
        control || alt
    }
}

/// Resolution produced by `TerminalModifierKeyEncoder` for a single text or
/// special-key event while sticky modifiers are evaluated.
public enum TerminalModifierOutcome: Equatable, Sendable {
    /// Leave the input unmodified and let the caller forward it normally.
    /// When `clearModifiers` is `true`, pending sticky modifiers must be reset.
    case passthrough(clearModifiers: Bool)

    /// Consume the input atomically and send `keys` directly as one batch.
    case send([TmuxKey], clearModifiers: Bool)

    /// Consume and drop the input (send nothing), clearing pending modifiers.
    /// Used by the conservative `Ctrl+Alt` non-letter boundary so unsupported
    /// combinations never submit accidental text or bare Escape.
    case dropAndClear
}

/// Pure, platform-independent encoder that combines sticky `Ctrl` / `Alt`
/// modifiers with incoming text or special keys into a single atomic `[TmuxKey]`
/// payload.
///
/// Key contracts:
/// - `Alt` + ASCII alphanumeric -> `[.alt(char)]` (single tmux `M-<char>`).
/// - `Alt` + printable non-alphanumeric ASCII -> `[.text("\u{1b}\(char)")]`
///   (single tmux `send-keys -H 1b ...` frame, never split across packets).
/// - `Alt` + Enter / Backspace / Arrows / Tab / Space -> single atomic escape
///   sequence in `.text(...)`; `Alt` + Escape -> single `[.escape]`.
/// - `Ctrl+Alt` supports ASCII letters only (`[.ctrlAlt(lowercased)]`); every
///   other single key drops safely (`.dropAndClear`) so it cannot accidentally
///   submit or corrupt remote state.
/// - Multi-character strings (paste/dictation) and non-ASCII text (IME commits,
///   emoji) never receive a synthetic ESC prefix; they pass through unmodified
///   and clear pending modifiers.
public enum TerminalModifierKeyEncoder {
    public static func encodeText(
        _ text: String,
        modifiers: TerminalModifierState,
        backspaceSendsControlH: Bool = false
    ) -> TerminalModifierOutcome {
        guard modifiers.isActive else {
            return .passthrough(clearModifiers: false)
        }
        guard !text.isEmpty else {
            return .passthrough(clearModifiers: false)
        }

        if text == "\n" || text == "\r" {
            if modifiers.alt {
                return encodeSpecialKey(
                    .enter,
                    modifiers: modifiers,
                    backspaceSendsControlH: backspaceSendsControlH
                )
            }
            // Match SwiftTerm's non-Kitty Ctrl-only path (`applyControlToEventCharacters`),
            // which emits nothing for Ctrl+Return and clears the sticky control state so
            // an unmapped Ctrl+Return never accidentally submits an unfinished command.
            return .dropAndClear
        }

        let scalars = text.unicodeScalars
        guard scalars.count == 1, let scalar = scalars.first, scalar.isASCII else {
            // Multi-character input (paste/word) or non-ASCII (CJK IME/emoji):
            // never wrap in ESC, pass through unmodified and reset modifiers.
            return .passthrough(clearModifiers: true)
        }

        let value = scalar.value
        let character = Character(scalar)

        if modifiers.control, modifiers.alt {
            if let lowercasedLetter = lowercasedASCIILetter(value) {
                return .send([.ctrlAlt(lowercasedLetter)], clearModifiers: true)
            }
            return .dropAndClear
        }

        if modifiers.alt {
            switch value {
            case 0x1B:
                return .send([.escape], clearModifiers: true)
            case 0x09:
                return .send([.text("\u{1b}\t")], clearModifiers: true)
            case 0x08,
                 0x7F:
                return .send([.text(altBackspaceSequence(backspaceSendsControlH: backspaceSendsControlH))], clearModifiers: true)
            case 0x30...0x39,
                 0x41...0x5A,
                 0x61...0x7A:
                return .send([.alt(character)], clearModifiers: true)
            case 0x20...0x7E:
                return .send([.text("\u{1b}\(character)")], clearModifiers: true)
            default:
                return .passthrough(clearModifiers: true)
            }
        }

        // Control only — preserve SwiftTerm's exact `applyControlToEventCharacters`
        // plus `TmuxKey.from(bytes:)` byte-to-key mapping across all 128 ASCII scalars
        // (including Ctrl+I -> .tab, Ctrl+J -> .enter, Ctrl+M -> .enter).
        guard let controlByte = controlByte(for: value) else {
            // Unmapped Ctrl+ASCII characters (e.g. Ctrl+2, Ctrl+/, Ctrl+@) emit nothing
            // and clear the sticky control modifier, matching SwiftTerm's original path.
            return .dropAndClear
        }
        let keys = TmuxKey.from(bytes: Data([controlByte]))
        return keys.isEmpty ? .dropAndClear : .send(keys, clearModifiers: true)
    }

    public static func encodeSpecialKey(
        _ key: TmuxKey,
        modifiers: TerminalModifierState,
        backspaceSendsControlH: Bool = false
    ) -> TerminalModifierOutcome {
        guard modifiers.isActive else {
            return .passthrough(clearModifiers: false)
        }

        if case let .text(string) = key {
            return encodeText(
                string,
                modifiers: modifiers,
                backspaceSendsControlH: backspaceSendsControlH
            )
        }

        if modifiers.control, modifiers.alt {
            return .dropAndClear
        }

        if modifiers.alt {
            switch key {
            case .enter:
                return .send([.text("\u{1b}\r")], clearModifiers: true)
            case .backspace:
                return .send([.text(altBackspaceSequence(backspaceSendsControlH: backspaceSendsControlH))], clearModifiers: true)
            case .left:
                return .send([.text("\u{1b}[1;3D")], clearModifiers: true)
            case .right:
                return .send([.text("\u{1b}[1;3C")], clearModifiers: true)
            case .up:
                return .send([.text("\u{1b}[1;3A")], clearModifiers: true)
            case .down:
                return .send([.text("\u{1b}[1;3B")], clearModifiers: true)
            case .tab:
                return .send([.text("\u{1b}\t")], clearModifiers: true)
            case .space:
                return .send([.text("\u{1b} ")], clearModifiers: true)
            case .escape:
                return .send([.escape], clearModifiers: true)
            default:
                return .passthrough(clearModifiers: true)
            }
        }

        // Control only: preserve existing special-key behavior without consuming Ctrl.
        return .passthrough(clearModifiers: false)
    }

    private static func controlByte(for value: UInt32) -> UInt8? {
        switch value {
        case 0x41...0x5A: // A...Z
            UInt8(value - 0x40)
        case 0x61...0x7A: // a...z
            UInt8(value - 0x60)
        case 0x20: // Space -> NUL
            0x00
        case 0x5B: // [ -> ESC
            0x1B
        case 0x5C: // \ -> FS
            0x1C
        case 0x5D: // ] -> GS
            0x1D
        case 0x5E,
             0x36: // ^ or 6 -> RS
            0x1E
        case 0x5F: // _ -> US
            0x1F
        default:
            nil
        }
    }

    private static func lowercasedASCIILetter(_ value: UInt32) -> Character? {
        if (0x41...0x5A).contains(value) {
            return UnicodeScalar(value | 0x20).map(Character.init)
        }
        if (0x61...0x7A).contains(value) {
            return UnicodeScalar(value).map(Character.init)
        }
        return nil
    }

    private static func altBackspaceSequence(backspaceSendsControlH: Bool) -> String {
        backspaceSendsControlH ? "\u{1b}\u{08}" : "\u{1b}\u{7f}"
    }
}
