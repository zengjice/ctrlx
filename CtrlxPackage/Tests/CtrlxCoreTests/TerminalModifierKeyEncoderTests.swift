import CtrlxCore
import CtrlxNetworking
import Foundation
import Testing

@Suite("Terminal sticky modifier key encoder")
struct TerminalModifierKeyEncoderTests {
    // MARK: - TC5: Alt single-modifier matrix

    @Test("Inactive modifiers pass through all text and special keys unmodified")
    func inactiveModifiersPassThrough() {
        let inactive = TerminalModifierState()
        #expect(TerminalModifierKeyEncoder.encodeText("b", modifiers: inactive) == .passthrough(clearModifiers: false))
        #expect(TerminalModifierKeyEncoder.encodeText("\n", modifiers: inactive) == .passthrough(clearModifiers: false))
        #expect(TerminalModifierKeyEncoder.encodeSpecialKey(.left, modifiers: inactive) == .passthrough(clearModifiers: false))
        #expect(TerminalModifierKeyEncoder.encodeSpecialKey(.backspace, modifiers: inactive) == .passthrough(clearModifiers: false))
    }

    @Test("Alt encodes ASCII letters (upper/lower) and digits as single atomic .alt(char)")
    func altASCIIAlphanumerics() {
        let alt = TerminalModifierState(alt: true)
        for char in "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789" {
            let outcome = TerminalModifierKeyEncoder.encodeText(String(char), modifiers: alt)
            #expect(outcome == .send([.alt(char)], clearModifiers: true))
        }
    }

    @Test("Alt encodes printable non-alphanumeric ASCII as single atomic ESC+char .text")
    func altPrintableNonAlphanumerics() {
        let alt = TerminalModifierState(alt: true)
        let symbols = [".", "/", "-", "~", "|", " ", "$", "_", "[", "]", "<", ">", "\\", "+", "*", "=", "%", "`"]
        for symbol in symbols {
            let outcome = TerminalModifierKeyEncoder.encodeText(symbol, modifiers: alt)
            #expect(outcome == .send([.text("\u{1b}\(symbol)")], clearModifiers: true))
        }
    }

    @Test("Alt encodes Enter, Backspace, arrows, Tab, Space, and Escape atomically")
    func altSpecialKeys() {
        let alt = TerminalModifierState(alt: true)

        #expect(TerminalModifierKeyEncoder.encodeText("\n", modifiers: alt) == .send([.text("\u{1b}\r")], clearModifiers: true))
        #expect(TerminalModifierKeyEncoder.encodeText("\r", modifiers: alt) == .send([.text("\u{1b}\r")], clearModifiers: true))
        #expect(TerminalModifierKeyEncoder.encodeSpecialKey(.enter, modifiers: alt) == .send([.text("\u{1b}\r")], clearModifiers: true))

        #expect(
            TerminalModifierKeyEncoder.encodeSpecialKey(.backspace, modifiers: alt, backspaceSendsControlH: false)
                == .send([.text("\u{1b}\u{7f}")], clearModifiers: true)
        )
        #expect(
            TerminalModifierKeyEncoder.encodeSpecialKey(.backspace, modifiers: alt, backspaceSendsControlH: true)
                == .send([.text("\u{1b}\u{08}")], clearModifiers: true)
        )

        #expect(TerminalModifierKeyEncoder.encodeSpecialKey(.left, modifiers: alt) == .send([.text("\u{1b}[1;3D")], clearModifiers: true))
        #expect(TerminalModifierKeyEncoder.encodeSpecialKey(.right, modifiers: alt) == .send([.text("\u{1b}[1;3C")], clearModifiers: true))
        #expect(TerminalModifierKeyEncoder.encodeSpecialKey(.up, modifiers: alt) == .send([.text("\u{1b}[1;3A")], clearModifiers: true))
        #expect(TerminalModifierKeyEncoder.encodeSpecialKey(.down, modifiers: alt) == .send([.text("\u{1b}[1;3B")], clearModifiers: true))
        #expect(TerminalModifierKeyEncoder.encodeSpecialKey(.tab, modifiers: alt) == .send([.text("\u{1b}\t")], clearModifiers: true))
        #expect(TerminalModifierKeyEncoder.encodeSpecialKey(.space, modifiers: alt) == .send([.text("\u{1b} ")], clearModifiers: true))
        #expect(TerminalModifierKeyEncoder.encodeSpecialKey(.text("$"), modifiers: alt) == .send([.text("\u{1b}$")], clearModifiers: true))

        // Alt + Escape emits a single Escape (never double ESC).
        #expect(TerminalModifierKeyEncoder.encodeSpecialKey(.escape, modifiers: alt) == .send([.escape], clearModifiers: true))
    }

    // MARK: - TC6: Ctrl+Alt, A2 conservative boundary, and IME/paste protection

    @Test("Ctrl+Alt encodes ASCII letters (case-insensitive) as .ctrlAlt(lowercased)")
    func ctrlAltASCIILetters() {
        let ctrlAlt = TerminalModifierState(control: true, alt: true)
        for (input, expected) in zip("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ", "abcdefghijklmnopqrstuvwxyzabcdefghijklmnopqrstuvwxyz") {
            let outcome = TerminalModifierKeyEncoder.encodeText(String(input), modifiers: ctrlAlt)
            #expect(outcome == .send([.ctrlAlt(expected)], clearModifiers: true))
        }
    }

    @Test("A2 ruling: Ctrl+Alt drops non-letter single keys without sending and clears modifiers")
    func ctrlAltDropsNonLetters() {
        let ctrlAlt = TerminalModifierState(control: true, alt: true)

        for nonLetter in ["0", "1", "9", ".", "/", "-", "~", "|", " ", "$", "\n", "\r"] {
            #expect(TerminalModifierKeyEncoder.encodeText(nonLetter, modifiers: ctrlAlt) == .dropAndClear)
        }

        let specialKeys: [TmuxKey] = [
            .left, .right, .up, .down, .backspace, .enter, .tab, .space, .escape, .text("$"), .text("1"),
        ]
        for key in specialKeys {
            #expect(TerminalModifierKeyEncoder.encodeSpecialKey(key, modifiers: ctrlAlt) == .dropAndClear)
        }
    }

    @Test("Multi-character and non-ASCII text (IME/paste/emoji) pass through unmodified and clear modifiers")
    func multiCharAndNonASCIIPassThrough() {
        let modifiersList = [
            TerminalModifierState(alt: true),
            TerminalModifierState(control: true, alt: true),
            TerminalModifierState(control: true),
        ]
        let texts = ["hello", "git status", "你", "你好", "🚀", "a\nb"]

        for modifiers in modifiersList {
            for text in texts {
                #expect(
                    TerminalModifierKeyEncoder.encodeText(text, modifiers: modifiers)
                        == .passthrough(clearModifiers: true)
                )
            }
        }
    }

    @Test("P2-3: Control-only matches SwiftTerm non-Kitty + TmuxKey.from(bytes:) across all 128 ASCII scalars")
    func controlOnlyEncoding() {
        let ctrl = TerminalModifierState(control: true)

        // Exhaustive 128-ASCII comparison against locked SwiftTerm `applyControlToEventCharacters`
        // followed by `TmuxKey.from(bytes:)`.
        func baselineSwiftTermControlOutcome(_ scalarValue: UInt32) -> TerminalModifierOutcome {
            let byte: UInt8? = switch scalarValue {
            case 0x41...0x5A: UInt8(scalarValue - 0x40)
            case 0x61...0x7A: UInt8(scalarValue - 0x60)
            case 0x5C: 0x1C
            case 0x5F: 0x1F
            case 0x5D: 0x1D
            case 0x5B: 0x1B
            case 0x5E,
                 0x36: 0x1E
            case 0x20: 0x00
            default: nil
            }
            guard let byte else { return .dropAndClear }
            let keys = TmuxKey.from(bytes: Data([byte]))
            return keys.isEmpty ? .dropAndClear : .send(keys, clearModifiers: true)
        }

        for scalarValue: UInt32 in 0x00...0x7F {
            let text = String(UnicodeScalar(scalarValue)!)
            let actual = TerminalModifierKeyEncoder.encodeText(text, modifiers: ctrl)
            let expected = baselineSwiftTermControlOutcome(scalarValue)
            #expect(actual == expected, "Mismatch for Ctrl + ASCII 0x\(String(scalarValue, radix: 16))")
        }

        // Explicit spot checks including Ctrl+I/J/M (0x09/0x0A/0x0D) and unmapped Return/digits.
        #expect(TerminalModifierKeyEncoder.encodeText("c", modifiers: ctrl) == .send([.ctrl("c")], clearModifiers: true))
        #expect(TerminalModifierKeyEncoder.encodeText("C", modifiers: ctrl) == .send([.ctrl("c")], clearModifiers: true))
        #expect(TerminalModifierKeyEncoder.encodeText("i", modifiers: ctrl) == .send([.tab], clearModifiers: true))
        #expect(TerminalModifierKeyEncoder.encodeText("I", modifiers: ctrl) == .send([.tab], clearModifiers: true))
        #expect(TerminalModifierKeyEncoder.encodeText("j", modifiers: ctrl) == .send([.enter], clearModifiers: true))
        #expect(TerminalModifierKeyEncoder.encodeText("J", modifiers: ctrl) == .send([.enter], clearModifiers: true))
        #expect(TerminalModifierKeyEncoder.encodeText("m", modifiers: ctrl) == .send([.enter], clearModifiers: true))
        #expect(TerminalModifierKeyEncoder.encodeText("M", modifiers: ctrl) == .send([.enter], clearModifiers: true))
        #expect(TerminalModifierKeyEncoder.encodeText(" ", modifiers: ctrl) == .send([.ctrl("@")], clearModifiers: true))
        #expect(TerminalModifierKeyEncoder.encodeText("[", modifiers: ctrl) == .send([.escape], clearModifiers: true))
        #expect(TerminalModifierKeyEncoder.encodeText("\\", modifiers: ctrl) == .send([.text("\u{1c}")], clearModifiers: true))
        #expect(TerminalModifierKeyEncoder.encodeText("]", modifiers: ctrl) == .send([.text("\u{1d}")], clearModifiers: true))
        #expect(TerminalModifierKeyEncoder.encodeText("^", modifiers: ctrl) == .send([.text("\u{1e}")], clearModifiers: true))
        #expect(TerminalModifierKeyEncoder.encodeText("6", modifiers: ctrl) == .send([.text("\u{1e}")], clearModifiers: true))
        #expect(TerminalModifierKeyEncoder.encodeText("_", modifiers: ctrl) == .send([.text("\u{1f}")], clearModifiers: true))
        #expect(TerminalModifierKeyEncoder.encodeText("\n", modifiers: ctrl) == .dropAndClear)
        #expect(TerminalModifierKeyEncoder.encodeText("\r", modifiers: ctrl) == .dropAndClear)
        #expect(TerminalModifierKeyEncoder.encodeText("2", modifiers: ctrl) == .dropAndClear)

        // Special keys (toolbar/accessory) remain untouched when only Ctrl is active (Alt off).
        for special: TmuxKey in [.enter, .space, .escape, .left, .right, .up, .down, .backspace, .tab] {
            #expect(TerminalModifierKeyEncoder.encodeSpecialKey(special, modifiers: ctrl) == .passthrough(clearModifiers: false))
        }
    }
}
