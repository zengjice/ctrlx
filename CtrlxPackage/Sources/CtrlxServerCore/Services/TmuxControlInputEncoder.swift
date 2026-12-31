#if os(macOS)
    import CtrlxNetworking
    import Foundation

    /// Encodes small interactive input batches for tmux control mode.
    ///
    /// Literal bytes use `send-keys -H`, so user text never enters tmux's
    /// command grammar. Named keys come from a fixed allow-list. Large pastes,
    /// delays, and unsupported control characters return `nil` and stay on the
    /// existing process-based path.
    package enum TmuxControlInputEncoder {
        package static let maximumHexBytes = 4_096

        private enum Segment {
            case hexadecimal([UInt8])
            case named([String])
        }

        /// Mouse reports and other raw input must stay byte-exact, including
        /// non-UTF8 bytes. Validate the entire batch before allowing any write.
        package static func commands(paneId: String, rawBytes: Data) -> [String]? {
            guard isPaneId(paneId), rawBytes.count <= maximumHexBytes else { return nil }
            guard !rawBytes.isEmpty else { return [] }
            let encoded = rawBytes.map { String(format: "%02x", $0) }.joined(separator: " ")
            return ["send-keys -t \(paneId) -H \(encoded)"]
        }

        package static func commands(paneId: String, keys: [TmuxKey]) -> [String]? {
            guard isPaneId(paneId), keys.count <= maximumHexBytes else { return nil }

            var segments: [Segment] = []
            var hexadecimalByteCount = 0

            for key in keys {
                switch key {
                case .delay:
                    return nil

                case let .text(text):
                    let utf8 = text.utf8
                    guard utf8.count <= maximumHexBytes - hexadecimalByteCount else { return nil }
                    let bytes = Array(utf8)
                    hexadecimalByteCount += bytes.count
                    appendHexadecimal(bytes, to: &segments)

                case let .ctrl(character):
                    guard let name = safeModifierKeyName(prefix: "C-", character: character) else { return nil }
                    appendNamed(name, to: &segments)

                case let .alt(character):
                    guard let name = safeModifierKeyName(prefix: "M-", character: character) else { return nil }
                    appendNamed(name, to: &segments)

                case let .ctrlAlt(character):
                    guard let name = safeModifierKeyName(prefix: "C-M-", character: character) else { return nil }
                    appendNamed(name, to: &segments)

                default:
                    guard let name = namedKey(for: key) else { return nil }
                    appendNamed(name, to: &segments)
                }
            }

            return segments.compactMap { segment in
                switch segment {
                case let .hexadecimal(bytes):
                    guard !bytes.isEmpty else { return nil }
                    let encoded = bytes
                        .map { String(format: "%02x", $0) }
                        .joined(separator: " ")
                    return "send-keys -t \(paneId) -H \(encoded)"

                case let .named(names):
                    guard !names.isEmpty else { return nil }
                    return "send-keys -t \(paneId) \(names.joined(separator: " "))"
                }
            }
        }

        private static func appendHexadecimal(_ bytes: [UInt8], to segments: inout [Segment]) {
            guard !bytes.isEmpty else { return }
            if case let .hexadecimal(existing)? = segments.last {
                segments[segments.count - 1] = .hexadecimal(existing + bytes)
            } else {
                segments.append(.hexadecimal(bytes))
            }
        }

        private static func appendNamed(_ name: String, to segments: inout [Segment]) {
            if case let .named(existing)? = segments.last {
                segments[segments.count - 1] = .named(existing + [name])
            } else {
                segments.append(.named([name]))
            }
        }

        private static func namedKey(for key: TmuxKey) -> String? {
            switch key {
            case .enter: "Enter"
            case .shiftEnter: "S-Enter"
            case .escape: "Escape"
            case .tab: "Tab"
            case .backtab: "BTab"
            case .space: "Space"
            case .backspace: "BSpace"
            case .delete: "Delete"
            case .up: "Up"
            case .down: "Down"
            case .left: "Left"
            case .right: "Right"
            case .home: "Home"
            case .end: "End"
            case .pageUp: "PageUp"
            case .pageDown: "PageDown"
            case .text,
                 .ctrl,
                 .alt,
                 .ctrlAlt,
                 .delay: nil
            }
        }

        /// Only ASCII alphanumeric characters produce unambiguous, unquoted tmux
        /// modifier key tokens (`C-a`, `M-d`, `C-M-x`) that preserve tmux
        /// `extended-keys` / `modifyOtherKeys` encoding and cannot break
        /// control-mode or `if-shell` tokenization. Other characters fall back
        /// as a whole batch to the process path.
        private static func safeModifierKeyName(prefix: String, character: Character) -> String? {
            let scalars = String(character).unicodeScalars
            guard scalars.count == 1, let value = scalars.first?.value else { return nil }
            let isASCIIAlphanumeric =
                (0x30...0x39).contains(value)
                    || (0x41...0x5A).contains(value)
                    || (0x61...0x7A).contains(value)
            guard isASCIIAlphanumeric else { return nil }
            return "\(prefix)\(character)"
        }

        private static func isPaneId(_ value: String) -> Bool {
            let bytes = Array(value.utf8)
            guard bytes.count > 1, bytes[0] == UInt8(ascii: "%") else { return false }
            return bytes.dropFirst().allSatisfy { (UInt8(ascii: "0")...UInt8(ascii: "9")).contains($0) }
        }
    }
#endif
