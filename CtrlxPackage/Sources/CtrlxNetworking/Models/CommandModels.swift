import Foundation

// MARK: - Character Codable

extension Character: @retroactive Codable {
    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let string = try container.decode(String.self)
        guard let char = string.first, string.count == 1 else {
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "Expected single character"
            )
        }
        self = char
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(String(self))
    }
}

// MARK: - Tmux Key

/// Represents a keystroke to send to tmux.
/// Either literal text or a special key that tmux interprets.
public enum TmuxKey: Codable, Sendable, Equatable {
    /// Literal text to send as-is
    case text(String)

    /// Special keys that tmux interprets
    case enter
    /// Shift+Enter — distinct from `.enter`. With `set -s extended-keys on`,
    /// tmux delivers this as the kitty CSI u sequence (`\e[13;2u`) so apps
    /// like Claude Code can map it to "insert newline" rather than "submit".
    case shiftEnter
    case escape
    case tab
    case backtab
    case space
    case backspace
    case delete

    /// Arrow keys
    case up
    case down
    case left
    case right

    /// Navigation keys
    case home
    case end
    case pageUp
    case pageDown

    /// Control key combinations (e.g., .ctrl("c") for Ctrl+C)
    case ctrl(Character)

    /// Alt/Meta key combinations (e.g., .alt("b") for Meta-b / word backward)
    case alt(Character)

    /// Control+Alt key combinations (e.g., .ctrlAlt("x") for Ctrl+Alt+X)
    case ctrlAlt(Character)

    /// Delay in milliseconds (not a real key, handled specially by executor)
    case delay(Int)

    /// The tmux key name for special keys, or the literal text
    public var tmuxKeyName: String {
        switch self {
        case let .text(string): string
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
        case let .ctrl(char): "C-\(char)"
        case let .alt(char): "M-\(char)"
        case let .ctrlAlt(char): "C-M-\(char)"
        case .delay: "" // Not a real key, handled by executor
        }
    }

    /// Short label for debug logging.
    public var debugLabel: String {
        switch self {
        case let .text(string): string
        case .enter: "⏎"
        case .shiftEnter: "⇧⏎"
        case .space: "␣"
        default: "[\(tmuxKeyName)]"
        }
    }

    /// Whether this key requires tmux literal mode (sends text as-is without interpretation).
    /// Only applies to `.text` - other cases like `.delay` are handled specially by the executor.
    public var requiresLiteralMode: Bool {
        if case .text = self {
            return true
        }
        return false
    }
}

// MARK: - Byte Parsing

public extension TmuxKey {
    /// Converts raw terminal bytes to an array of TmuxKey representations.
    ///
    /// Parses escape sequences (arrow keys, etc.), control characters, and regular text.
    /// This is the inverse of what tmux send-keys does - we take what SwiftTerm gives us
    /// and convert it back to logical keystrokes.
    ///
    /// Supports CSI and application-cursor SS3 navigation sequences, and the kitty
    /// keyboard protocol's CSI u encoding (e.g., `ESC [ 97 ; 5 u` for Ctrl+A).
    ///
    /// - Parameter data: Raw bytes from the terminal (e.g., from TerminalViewDelegate.send)
    /// - Returns: Array of TmuxKey values ready for transmission
    static func from(bytes data: Data) -> [TmuxKey] {
        var result: [TmuxKey] = []
        var index = data.startIndex
        var textBuffer = ""

        // Flush accumulated text to results
        func flushText() {
            if !textBuffer.isEmpty {
                result.append(.text(textBuffer))
                textBuffer = ""
            }
        }

        while index < data.endIndex {
            let byte = data[index]

            // Check for escape sequence
            if byte == 0x1B, index + 1 < data.endIndex {
                let nextByte = data[index + 1]

                // Application cursor mode uses ESC O instead of ESC [.
                // Decode navigation before the Alt/Meta fallback can split it.
                if nextByte == 0x4F, index + 2 < data.endIndex {
                    let finalByte = data[index + 2]
                    if
                        [0x41, 0x42, 0x43, 0x44, 0x48, 0x46].contains(finalByte),
                        let parsed = mapCsiFinalByte(params: [], finalByte: finalByte, nextIndex: index + 3) {
                        flushText()
                        result.append(contentsOf: parsed.keys)
                        index = parsed.nextIndex
                        continue
                    }
                }

                // CSI sequence: ESC [
                if nextByte == 0x5B, index + 2 < data.endIndex {
                    // Use general CSI parser that handles both simple and parameterized sequences
                    if let parsed = parseCsiSequence(data: data, escIndex: index) {
                        flushText()
                        result.append(contentsOf: parsed.keys)
                        index = parsed.nextIndex
                        continue
                    }

                    // Unrecognized or incomplete CSI — skip ESC byte only,
                    // let remaining bytes be processed normally
                    flushText()
                    result.append(.escape)
                    index = data.index(after: index)
                    continue
                }

                // Alt/Meta key: ESC followed by printable character
                if nextByte >= 0x20, nextByte < 0x7F {
                    flushText()
                    let char = Character(UnicodeScalar(nextByte))
                    result.append(.alt(char))
                    index = data.index(index, offsetBy: 2)
                    continue
                }

                // Bare escape
                flushText()
                result.append(.escape)
                index = data.index(after: index)
                continue
            }

            // Control characters
            // Note: Order matters! Specific cases must come before the range.
            switch byte {
            case 0x00: // Ctrl+@ or Ctrl+Space
                flushText()
                result.append(.ctrl("@"))
            case 0x09: // Tab (Ctrl+I generates 0x09, but Tab is the expected behavior)
                flushText()
                result.append(.tab)
            case 0x0A,
                 0x0D: // Line feed, Carriage return → Enter
                flushText()
                result.append(.enter)
            case 0x01...0x1A: // Ctrl+A through Ctrl+Z (excluding 0x09, 0x0A, 0x0D handled above)
                flushText()
                let letter = Character(UnicodeScalar(byte - 1 + UInt8(ascii: "a")))
                result.append(.ctrl(letter))
            case 0x1B: // Escape (bare, handled above for sequences)
                flushText()
                result.append(.escape)
            case 0x20: // Space
                flushText()
                result.append(.space)
            case 0x7F: // DEL - typically backspace on modern terminals
                flushText()
                result.append(.backspace)
            case 0x21...0x7E: // Printable ASCII
                textBuffer.append(Character(UnicodeScalar(byte)))
            default:
                // High bytes - try to decode as UTF-8
                // Determine expected character length from leading byte
                let charLen: Int
                switch byte {
                case 0xC0...0xDF: charLen = 2
                case 0xE0...0xEF: charLen = 3
                case 0xF0...0xF7: charLen = 4
                default: charLen = 1
                }
                let remaining = data[index...]
                if
                    remaining.count >= charLen,
                    let string = String(data: Data(remaining.prefix(charLen)), encoding: .utf8),
                    let char = string.first {
                    textBuffer.append(char)
                    index = data.index(index, offsetBy: charLen)
                    continue
                }
                // Invalid UTF-8 byte - use replacement character instead of silently dropping
                textBuffer.append("\u{FFFD}")
            }

            index = data.index(after: index)
        }

        flushText()
        return result
    }
}

// MARK: - CSI Sequence Parsing

private extension TmuxKey {
    /// Result of parsing a CSI sequence.
    struct CsiParseResult {
        let keys: [TmuxKey]
        let nextIndex: Data.Index
    }

    /// Parses a CSI sequence starting at `escIndex` (pointing to ESC byte).
    ///
    /// Handles both simple sequences (`ESC [ C` for Right) and parameterized ones
    /// (`ESC [ 1 ; 5 C` for Ctrl+Right, `ESC [ 97 ; 5 u` for Ctrl+A in kitty protocol).
    ///
    /// Returns parsed keys and the index after the sequence, or nil if the sequence
    /// is incomplete or contains invalid bytes.
    static func parseCsiSequence(data: Data, escIndex: Data.Index) -> CsiParseResult? {
        // Start after ESC [
        var j = escIndex + 2
        var params: [Int] = []
        var currentParam = 0
        var hasDigit = false

        // Collect parameters: digits separated by semicolons
        while j < data.endIndex {
            let b = data[j]
            if b >= 0x30, b <= 0x39 { // '0'-'9'
                currentParam = currentParam &* 10 &+ Int(b - 0x30)
                // Cap at max Unicode codepoint to prevent wrapping on adversarial input
                if currentParam > 0x10FFFF {
                    return nil
                }
                hasDigit = true
                j += 1
            } else if b == 0x3B { // ';'
                params.append(hasDigit ? currentParam : 0)
                currentParam = 0
                hasDigit = false
                j += 1
            } else if b >= 0x40, b <= 0x7E { // Final byte (@ through ~)
                if hasDigit || !params.isEmpty {
                    params.append(currentParam)
                }
                let nextIndex = j + 1
                // Modified arrows have no named TmuxKey case. Preserve their
                // CSI bytes using the existing literal transport; collapsing
                // them to .left/.up/etc. loses Shift/Alt/Control before tmux.
                if
                    (0x41...0x44).contains(b), params.count == 2,
                    params[0] == 1, (2...8).contains(params[1]) {
                    let sequence = String(decoding: data[escIndex..<nextIndex], as: UTF8.self)
                    return CsiParseResult(keys: [.text(sequence)], nextIndex: nextIndex)
                }
                return mapCsiFinalByte(params: params, finalByte: b, nextIndex: nextIndex)
            } else {
                return nil // Invalid byte in CSI params
            }
        }
        return nil // Incomplete sequence
    }

    /// Maps a CSI final byte (with parsed parameters) to TmuxKey values.
    static func mapCsiFinalByte(
        params: [Int],
        finalByte: UInt8,
        nextIndex: Data.Index
    ) -> CsiParseResult? {
        switch finalByte {
        case 0x41: // A — Up
            return CsiParseResult(keys: [.up], nextIndex: nextIndex)
        case 0x42: // B — Down
            return CsiParseResult(keys: [.down], nextIndex: nextIndex)
        case 0x43: // C — Right
            return CsiParseResult(keys: [.right], nextIndex: nextIndex)
        case 0x44: // D — Left
            return CsiParseResult(keys: [.left], nextIndex: nextIndex)
        case 0x48: // H — Home
            return CsiParseResult(keys: [.home], nextIndex: nextIndex)
        case 0x46: // F — End
            return CsiParseResult(keys: [.end], nextIndex: nextIndex)
        case 0x5A: // Z — Backtab (Shift+Tab)
            return CsiParseResult(keys: [.backtab], nextIndex: nextIndex)
        case 0x7E: // ~ — Extended key, dispatched on first param
            guard let code = params.first else { return nil }
            switch code {
            case 3: return CsiParseResult(keys: [.delete], nextIndex: nextIndex)
            case 5: return CsiParseResult(keys: [.pageUp], nextIndex: nextIndex)
            case 6: return CsiParseResult(keys: [.pageDown], nextIndex: nextIndex)
            // SwiftTerm emits these around a system paste when the target has
            // enabled bracketed-paste mode. They are terminal input, not keys;
            // preserve the exact bytes so newlines inside the paste are not
            // interpreted as independent Enter submissions.
            case 200 where params.count == 1:
                return CsiParseResult(keys: [.text("\u{1B}[200~")], nextIndex: nextIndex)
            case 201 where params.count == 1:
                return CsiParseResult(keys: [.text("\u{1B}[201~")], nextIndex: nextIndex)
            default:
                // Unknown extended key — consume the sequence silently
                return CsiParseResult(keys: [], nextIndex: nextIndex)
            }
        case 0x75: // u — CSI u (kitty keyboard protocol key event)
            return mapCsiUKey(params: params, nextIndex: nextIndex)
        default:
            // Unknown final byte — consume the sequence to prevent garbage output
            return CsiParseResult(keys: [], nextIndex: nextIndex)
        }
    }

    /// Maps a CSI u (kitty keyboard protocol) sequence to TmuxKey values.
    ///
    /// Format: `ESC [ codepoint [; modifiers [; event-type]] u`
    ///
    /// Modifier encoding: value = 1 + (shift ? 1 : 0) + (alt ? 2 : 0) + (ctrl ? 4 : 0)
    static func mapCsiUKey(params: [Int], nextIndex: Data.Index) -> CsiParseResult? {
        guard let codepoint = params.first, codepoint > 0 else {
            return CsiParseResult(keys: [], nextIndex: nextIndex)
        }

        let modifier = params.count >= 2 ? params[1] : 1
        let hasShift = (modifier &- 1) & 1 != 0
        let hasCtrl = (modifier &- 1) & 4 != 0
        let hasAlt = (modifier &- 1) & 2 != 0

        // Map well-known codepoints to their TmuxKey equivalents.
        // Modifier-aware: Shift+Tab → backtab, Ctrl+letter → ctrl(char).
        // Other modifier combinations on special keys (e.g., Ctrl+Enter) are
        // passed as the base key since TmuxKey has no representation for them.
        switch codepoint {
        case 9: return CsiParseResult(keys: [hasShift ? .backtab : .tab], nextIndex: nextIndex)
        case 13: return CsiParseResult(keys: [hasShift ? .shiftEnter : .enter], nextIndex: nextIndex)
        case 27: return CsiParseResult(keys: [.escape], nextIndex: nextIndex)
        case 32: return CsiParseResult(keys: [.space], nextIndex: nextIndex)
        case 127: return CsiParseResult(keys: [.backspace], nextIndex: nextIndex)
        default:
            guard let scalar = UnicodeScalar(codepoint) else {
                return CsiParseResult(keys: [], nextIndex: nextIndex)
            }
            let char = Character(scalar)
            if hasCtrl, hasAlt, char.isLetter {
                return CsiParseResult(
                    keys: [.ctrlAlt(Character(char.lowercased()))],
                    nextIndex: nextIndex
                )
            } else if hasCtrl, char.isLetter {
                return CsiParseResult(
                    keys: [.ctrl(Character(char.lowercased()))],
                    nextIndex: nextIndex
                )
            } else if hasAlt {
                return CsiParseResult(keys: [.alt(char)], nextIndex: nextIndex)
            } else {
                return CsiParseResult(
                    keys: [.text(String(char))],
                    nextIndex: nextIndex
                )
            }
        }
    }
}

// MARK: - Command Spec Protocol

/// Protocol that maps a command to its expected response type.
/// Used for type-safe command sending on the client side.
public protocol CommandSpec: Codable, Sendable {
    /// The response type this command expects
    associatedtype Response: Sendable

    /// Wrap this spec in the CommandType enum for wire format
    var commandType: CommandType { get }
}

// MARK: - Concrete Command Specs

/// A bounded Host snapshot, independent of terminal/session state.
public struct ReadDashboard: CommandSpec, Equatable {
    public typealias Response = CommandResponseMessage
    public init() { }
    public var commandType: CommandType {
        .readDashboard(self)
    }
}

/// Install a CtrlX app update the Host previously verified.
///
/// The Host re-fetches its fixed installer endpoint and rejects the request if
/// the available version/build changed. Viewers cannot supply an installer URL.
public struct InstallCtrlXAppUpdate: CommandSpec, Equatable {
    public typealias Response = CommandResponseMessage

    /// The Host re-downloads and verifies the installer script before replying,
    /// so this command needs a longer response window than ordinary commands.
    public static let responseTimeout: TimeInterval = 30

    public let version: String
    public let build: String

    public init(version: String, build: String) {
        self.version = version
        self.build = build
    }

    public var commandType: CommandType {
        .installCtrlXAppUpdate(self)
    }
}

/// Ask the Host to refresh its verified CtrlX app update availability.
///
/// The response carries the resulting Host-owned state. Viewers never choose
/// the feed or supply an installer URL.
public struct CheckCtrlXAppUpdate: CommandSpec, Equatable {
    public typealias Response = CommandResponseMessage

    /// The Host fetches and verifies the installer script before replying.
    public static let responseTimeout: TimeInterval = 30

    public init() { }

    public var commandType: CommandType {
        .checkCtrlXAppUpdate(self)
    }
}

/// Send keystrokes to a tmux pane. Returns success/failure.
public struct SendKeystroke: CommandSpec, Equatable {
    public typealias Response = CommandResponseMessage

    public let keystrokes: [TmuxKey]
    /// Used for a draft submission, not continuous typing. Requires the Host's
    /// workspace-input capability before a Viewer may rely on this response.
    public let acknowledgeCompletion: Bool?

    public init(_ keystrokes: [TmuxKey], acknowledgeCompletion: Bool? = nil) {
        self.keystrokes = keystrokes
        self.acknowledgeCompletion = acknowledgeCompletion
    }

    public var commandType: CommandType {
        .sendKeystroke(self)
    }
}

/// A guarded intent; the host rechecks Codex's live empty composer and queue.
public struct ExpandCodexQuestions: CommandSpec, Equatable {
    public typealias Response = CommandResponseMessage
    public let expectedCount: Int
    public let expectedQuestionID: String?

    public init(expectedCount: Int, expectedQuestionID: String? = nil) {
        self.expectedCount = expectedCount
        self.expectedQuestionID = expectedQuestionID
    }

    public var commandType: CommandType {
        .expandCodexQuestions(self)
    }
}

/// Cancel the current operation (Ctrl+C). Returns success/failure.
public struct CancelOperation: CommandSpec, Equatable {
    public typealias Response = CommandResponseMessage

    public init() { }

    public var commandType: CommandType {
        .cancelOperation(self)
    }
}

/// Start streaming terminal output to iOS. Returns success/failure.
public struct StartTerminalStream: CommandSpec, Equatable {
    public typealias Response = CommandResponseMessage

    /// Identifies this specific viewer-side subscription attempt. Optional so
    /// older peers that encode an empty command remain wire-compatible.
    public let leaseId: UUID?

    public init(leaseId: UUID? = nil) {
        self.leaseId = leaseId
    }

    public var commandType: CommandType {
        .startTerminalStream(self)
    }
}

/// Stop streaming terminal output to iOS. Returns success/failure.
public struct StopTerminalStream: CommandSpec, Equatable {
    public typealias Response = CommandResponseMessage

    /// Only the matching lease may release a modern subscription. Nil retains
    /// the legacy empty-command wire format and semantics for older peers.
    public let leaseId: UUID?

    public init(leaseId: UUID? = nil) {
        self.leaseId = leaseId
    }

    public var commandType: CommandType {
        .stopTerminalStream(self)
    }
}

/// Explicitly resizes a Host tmux window to dimensions chosen by a Viewer.
///
/// A tmux window has one shared rows/columns grid, so current Hosts accept this
/// command only when `userInitiated` is `true`. The optional marker preserves
/// decoding compatibility while letting Hosts reject legacy automatic requests.
public struct ResizeTmuxPane: CommandSpec, Equatable {
    public typealias Response = CommandResponseMessage

    /// Terminal width in columns
    public let width: Int

    /// Terminal height in rows
    public let height: Int

    /// `true` for Fit, explicit terminal-tab entry, or creation-scoped sizing.
    /// Missing and `false` values are rejected by current Hosts.
    public let userInitiated: Bool?

    public init(width: Int, height: Int, userInitiated: Bool? = nil) {
        self.width = width
        self.height = height
        self.userInitiated = userInitiated
    }

    public var commandType: CommandType {
        .resizeTmuxPane(self)
    }
}

/// Request a new shared terminal-window layout for a tmux session.
///
/// The Viewer never assigns a revision. The Host validates both window IDs,
/// updates its canonical snapshot and publishes the Host-assigned revision.
public struct SetSharedTerminalLayout: CommandSpec, Equatable {
    public typealias Response = CommandResponseMessage

    public let sessionName: String
    public let leftWindowId: String
    public let rightWindowIds: [String]
    public let selectedRightWindowId: String?
    public let splitRatio: Double
    /// Explicit removals also apply to terminals hidden from this Viewer's tab strip.
    public let removedRightWindowIds: [String]?
    /// Opts into acknowledgement before the full snapshot, with the committed layout in the reply.
    public var includeCommittedLayout: Bool?

    public init(
        sessionName: String,
        leftWindowId: String,
        rightWindowIds: [String] = [],
        selectedRightWindowId: String? = nil,
        splitRatio: Double = 0.5,
        removedRightWindowIds: [String]? = nil,
        includeCommittedLayout: Bool? = nil
    ) {
        self.sessionName = sessionName
        self.leftWindowId = leftWindowId
        self.rightWindowIds = rightWindowIds
        self.selectedRightWindowId = selectedRightWindowId
        self.splitRatio = splitRatio
        self.removedRightWindowIds = removedRightWindowIds
        self.includeCommittedLayout = includeCommittedLayout
    }

    public var commandType: CommandType {
        .setSharedTerminalLayout(self)
    }
}

/// Create a new tmux session. Returns success/failure.
public struct CreateTmuxSession: CommandSpec, Equatable {
    public typealias Response = CommandResponseMessage

    /// Base name for the session
    public let sessionName: String

    /// Terminal width in columns
    public let width: Int

    /// Terminal height in rows
    public let height: Int

    /// Optional working directory to start the session in
    public let workingDirectory: String?

    /// Optional config-dir value (e.g. `CLAUDE_CONFIG_DIR`) to set on the session.
    /// Used when the project being launched was discovered under a non-default
    /// config folder so the agent picks up the right config.
    public let configDir: String?

    /// Id of the plugin whose agent to launch when `workingDirectory` is supplied
    /// (and the plugin's auto-run setting is enabled). New requests default to
    /// Codex; decoding legacy viewers without a plugin ID still preserves Claude.
    public let pluginID: String

    /// Explicit directory launches must fail instead of silently opening a shell
    /// when the selected agent is unavailable or auto-run is disabled.
    public let requireAgentLaunch: Bool

    /// Requires supportsSessionWorktrees; older Hosts would ignore this field.
    public let worktree: ForkAgentSession.Worktree?

    /// Optional Provider selected on the Host. Older Hosts ignore it, so
    /// Viewers only send it when the matching presentation advertised choices.
    public let providerID: String?

    /// When true on a Host advertising `supportsSessionCreateIfMissing`, reuse
    /// an existing session with the exact `sessionName` instead of creating a suffixed copy.
    public let ifMissing: Bool?

    /// Optional explicit name for the first window (requires `supportsExtendedRemoteLaunch`).
    public let windowName: String?

    /// Optional extra CLI arguments forwarded to the launched Agent command
    /// (requires `supportsExtendedRemoteLaunch`).
    public let extraArgs: [String]?

    /// When true, workbench / workflow launches reuse an existing single-directory
    /// backing tmux session for `workingDirectory` instead of creating a duplicate
    /// session. Explicit CLI `session.create(if_missing: false)` leaves this nil/false
    /// to preserve named session creation.
    public let reuseDirectorySession: Bool?

    public init(
        sessionName: String,
        width: Int,
        height: Int,
        workingDirectory: String? = nil,
        configDir: String? = nil,
        pluginID: String = AgentLaunchDefaults.pluginID,
        requireAgentLaunch: Bool = false,
        worktree: ForkAgentSession.Worktree? = nil,
        providerID: String? = nil,
        ifMissing: Bool? = nil,
        windowName: String? = nil,
        extraArgs: [String]? = nil,
        reuseDirectorySession: Bool? = nil
    ) {
        self.sessionName = sessionName
        self.width = width
        self.height = height
        self.workingDirectory = workingDirectory
        self.configDir = configDir
        self.pluginID = pluginID
        self.requireAgentLaunch = requireAgentLaunch
        self.worktree = worktree
        self.providerID = providerID
        self.ifMissing = ifMissing
        self.windowName = windowName
        self.extraArgs = extraArgs
        self.reuseDirectorySession = reuseDirectorySession
    }

    public var commandType: CommandType {
        .createTmuxSession(self)
    }

    // MARK: - Codable

    /// Older viewers omit the plugin/strict-launch fields. Preserve their
    /// Claude default and optional auto-run behavior.
    private enum CodingKeys: String, CodingKey {
        case sessionName
        case width
        case height
        case workingDirectory
        case configDir
        case pluginID
        case requireAgentLaunch
        case worktree
        case providerID
        case ifMissing
        case windowName
        case extraArgs
        case reuseDirectorySession
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.sessionName = try container.decode(String.self, forKey: .sessionName)
        self.width = try container.decode(Int.self, forKey: .width)
        self.height = try container.decode(Int.self, forKey: .height)
        self.workingDirectory = try container.decodeIfPresent(String.self, forKey: .workingDirectory)
        self.configDir = try container.decodeIfPresent(String.self, forKey: .configDir)
        self.pluginID = try container.decodeIfPresent(String.self, forKey: .pluginID) ?? "claude-code"
        self.requireAgentLaunch = try container.decodeIfPresent(Bool.self, forKey: .requireAgentLaunch) ?? false
        self.worktree = try container.decodeIfPresent(ForkAgentSession.Worktree.self, forKey: .worktree)
        self.providerID = try container.decodeIfPresent(String.self, forKey: .providerID)
        self.ifMissing = try container.decodeIfPresent(Bool.self, forKey: .ifMissing)
        self.windowName = try container.decodeIfPresent(String.self, forKey: .windowName)
        self.extraArgs = try container.decodeIfPresent([String].self, forKey: .extraArgs)
        self.reuseDirectorySession = try container.decodeIfPresent(Bool.self, forKey: .reuseDirectorySession)
    }
}

/// Rename a tmux session on the host. Returns success/failure.
public struct RenameTmuxSession: CommandSpec, Equatable {
    public typealias Response = CommandResponseMessage

    /// Current tmux session name.
    public let sessionName: String

    /// Requested replacement name.
    public let newName: String

    public init(sessionName: String, newName: String) {
        self.sessionName = sessionName
        self.newName = newName
    }

    public var commandType: CommandType {
        .renameTmuxSession(self)
    }
}

/// Set a custom description for a tmux session. Returns success/failure.
/// When handled by the host, the description is applied to every pane in every
/// window and then pushed to all connected viewers, so it persists when
/// switching windows/tabs.
public struct SetSessionDescription: CommandSpec, Equatable {
    public typealias Response = CommandResponseMessage

    /// The session name to set the description for
    public let sessionName: String

    /// The custom description text, or nil to clear
    public let description: String?

    public init(sessionName: String, description: String?) {
        self.sessionName = sessionName
        self.description = description
    }

    public var commandType: CommandType {
        .setSessionDescription(self)
    }
}

/// Set a custom color for a tmux session. Returns success/failure.
/// Persisted as the tmux `@ctrlx-color` user option so the dot in the
/// sidebar comes back after restarting the host app.
public struct SetSessionColor: CommandSpec, Equatable {
    public typealias Response = CommandResponseMessage

    /// The session name to set the color for
    public let sessionName: String

    /// The color, or nil to clear
    public let color: RoomColor?

    public init(sessionName: String, color: RoomColor?) {
        self.sessionName = sessionName
        self.color = color
    }

    public var commandType: CommandType {
        .setSessionColor(self)
    }
}

/// Set a custom emoji icon for a tmux session. Returns success/failure.
/// Persisted as the tmux `@ctrlx-emoji` user option so the icon in the
/// sidebar comes back after restarting the host app.
public struct SetSessionEmoji: CommandSpec, Equatable {
    public typealias Response = CommandResponseMessage

    /// The session name to set the emoji for
    public let sessionName: String

    /// The emoji string, or nil to clear
    public let emoji: String?

    public init(sessionName: String, emoji: String?) {
        self.sessionName = sessionName
        self.emoji = emoji
    }

    public var commandType: CommandType {
        .setSessionEmoji(self)
    }
}

/// Pin or unpin a room across Mac and iOS.
/// Persisted as the tmux `@ctrlx-pinned` session option (and on resource-only rooms).
/// Requires `supportsSessionPinning`; older Hosts reject unknown commands.
public struct SetSessionPinned: CommandSpec, Equatable {
    public typealias Response = CommandResponseMessage

    /// The session name to pin or unpin
    public let sessionName: String

    /// Whether the room should be pinned
    public let pinned: Bool

    /// Resource room ID when pinning a resource-only room without tmux panes.
    public let resourceSessionID: UUID?

    public init(sessionName: String, pinned: Bool, resourceSessionID: UUID? = nil) {
        self.sessionName = sessionName
        self.pinned = pinned
        self.resourceSessionID = resourceSessionID
    }

    public var commandType: CommandType {
        .setSessionPinned(self)
    }
}

/// Set (or clear) a manual state override for a tmux session. Returns
/// success/failure. Unlike color/emoji this is a transient runtime override —
/// NOT persisted to tmux — that wins over the agent-driven sidebar indicator
/// until a later plugin state update clears it (issue #695). `state == nil`
/// reverts the session to its automatic, agent-driven state.
public struct SetSessionState: CommandSpec, Equatable {
    public typealias Response = CommandResponseMessage

    /// The session name to set the state override for
    public let sessionName: String

    /// The state override, or nil to clear (revert to automatic)
    public let state: CLIRoomState?

    public init(sessionName: String, state: CLIRoomState?) {
        self.sessionName = sessionName
        self.state = state
    }

    public var commandType: CommandType {
        .setSessionState(self)
    }
}

/// Structured feedback for the secondary Agent session title sync that runs
/// after a tmux tab rename (or via explicit `SyncAgentSessionTitle` retry).
public struct AgentSessionRenameFeedback: Codable, Equatable, Sendable {
    public enum Outcome: String, Codable, Sendable, Equatable {
        case applied
        case sent
        case unsupported
        case notSent
        case deferred
        case rejected
        case uncertain
    }

    public let outcome: Outcome
    public let message: String?
    public let canRetry: Bool

    public init(outcome: Outcome, message: String? = nil, canRetry: Bool = false) {
        self.outcome = outcome
        self.message = message
        self.canRetry = canRetry
    }
}

/// Rename a tmux window. Returns success/failure.
/// Applied on the host via `tmux rename-window`, which also implicitly disables
/// tmux's automatic-rename so the tab stops tracking the running command.
public struct SetWindowName: CommandSpec, Equatable {
    public typealias Response = CommandResponseMessage
    public static let commandTimeout: TimeInterval = 20

    /// The window to rename, in `sessionName:windowIndex` or `@window` form
    public let windowId: String

    /// The new window name. Empty strings are rejected by the host.
    public let name: String

    /// Original verified Agent control target captured when opening the rename
    /// editor. When `nil`, the Host renames the tmux tab only (zero RPC/keys).
    public let expectedAgentTarget: AgentSessionControlTarget?

    public init(windowId: String, name: String, expectedAgentTarget: AgentSessionControlTarget? = nil) {
        self.windowId = windowId
        self.name = name
        self.expectedAgentTarget = expectedAgentTarget
    }

    public var commandType: CommandType {
        .setWindowName(self)
    }
}

/// Retry synchronizing the active Agent session title without renaming the tmux
/// window again. The Host verifies both live window title freshness and target identity.
public struct SyncAgentSessionTitle: CommandSpec, Equatable {
    public typealias Response = CommandResponseMessage
    public static let commandTimeout: TimeInterval = 20

    public let windowId: String
    public let expectedTitle: String
    public let target: AgentSessionControlTarget

    public init(windowId: String, expectedTitle: String, target: AgentSessionControlTarget) {
        self.windowId = windowId
        self.expectedTitle = expectedTitle
        self.target = target
    }

    public var commandType: CommandType {
        .syncAgentSessionTitle(self)
    }
}

/// Reorder tmux windows inside a remote session so the windows match the
/// supplied id list. Applied on the host via `TmuxService.moveWindows`, which
/// swaps stable tmux window identities into the session's existing slots.
///
/// The viewer renders an optimistic order locally and then sends this command
/// to make the host's tmux state match. On success the host pushes a fresh
/// session state to every connected viewer, so the new order propagates back.
public struct MoveTmuxWindows: CommandSpec, Equatable {
    public typealias Response = CommandResponseMessage

    /// The session whose windows are being reordered.
    public let sessionName: String

    /// The desired order, listed as stable tmux window ids (`@N`). Every
    /// window in the session must appear exactly once. A host also accepts
    /// legacy `sessionName:N` ids from an older viewer.
    public let windowIds: [String]

    public init(sessionName: String, windowIds: [String]) {
        self.sessionName = sessionName
        self.windowIds = windowIds
    }

    public var commandType: CommandType {
        .moveTmuxWindows(self)
    }
}

/// Set yolo mode for a pane's Claude session. Returns success/failure.
public struct SetYoloMode: CommandSpec, Equatable {
    public typealias Response = CommandResponseMessage

    /// Whether to enable or disable yolo mode
    public let enabled: Bool

    public init(enabled: Bool) {
        self.enabled = enabled
    }

    public var commandType: CommandType {
        .setYoloMode(self)
    }
}

/// Mark a session as handled (user has seen it). Returns success/failure.
public struct MarkHandled: CommandSpec, Equatable {
    public typealias Response = CommandResponseMessage

    public let expectedInstance: AgentWorkflowInstance?
    public let expectedCompletion: PluginWorkflowTurn?
    /// Host-assigned completion event identifier for `.doneWorking` states,
    /// protecting plugins without a native `completionTurn` (e.g. OMP).
    public let expectedCompletionID: UUID?
    /// When true, restricts handling to panes currently in the bell's `Completed`
    /// attention bucket (excluding manual `cliSessionState == .waiting`, open
    /// questions/forms, and active workflow waiting/stalled states).
    public let completedAttentionOnly: Bool?

    public init(
        expectedInstance: AgentWorkflowInstance? = nil,
        expectedCompletion: PluginWorkflowTurn? = nil,
        expectedCompletionID: UUID? = nil,
        completedAttentionOnly: Bool? = nil
    ) {
        self.expectedInstance = expectedInstance
        self.expectedCompletion = expectedCompletion
        self.expectedCompletionID = expectedCompletionID
        self.completedAttentionOnly = completedAttentionOnly
    }

    public var isConditional: Bool {
        expectedInstance != nil || expectedCompletion != nil
    }

    public var requiresCompletionIDCapability: Bool {
        expectedCompletionID != nil
    }

    public func matches(_ pane: PaneState) -> Bool {
        if completedAttentionOnly == true, !pane.isCompletedAgentAttention {
            return false
        }
        if let expectedCompletionID {
            guard
                case .doneWorking = pane.agentSession?.state,
                pane.agentSession?.completionID == expectedCompletionID else {
                return false
            }
        }
        guard isConditional else { return true }
        guard
            let expectedInstance, let expectedCompletion,
            !expectedCompletion.nativeTurnID.isEmpty, !expectedCompletion.transcriptPath.isEmpty,
            case .doneWorking = pane.agentSession?.state else { return false }
        return pane.workspaceIdentity?.isSamePane(as: expectedInstance.workspacePane) == true
            && pane.agentSession?.pluginID == expectedInstance.pluginID
            && !expectedInstance.conversationID.isEmpty && pane.claudeSessionID == expectedInstance.conversationID
            && (pane.agentSession?.processRuntimeID == nil || pane.agentSession?.processRuntimeID == expectedInstance.processRuntimeID)
            && pane.agentSession?.completionTurn == expectedCompletion
    }

    public var commandType: CommandType {
        .markHandled(self)
    }
}

/// Split a tmux pane horizontally or vertically. On success, the response's `paneId` field contains the newly created pane's ID.
public struct SplitTmuxPane: CommandSpec, Equatable {
    public typealias Response = CommandResponseMessage

    /// Direction to split
    public let direction: SplitDirection
    /// Fraction of the target pane's usable dimension allocated to the new pane.
    public let sizeFraction: Double?

    public init(direction: SplitDirection, sizeFraction: Double? = nil) {
        self.direction = direction
        self.sizeFraction = sizeFraction
    }

    public var commandType: CommandType {
        .splitTmuxPane(self)
    }
}

/// Direction for splitting a tmux pane
public enum SplitDirection: String, Codable, Sendable {
    /// Split left-right (new pane appears to the right)
    case horizontal
    /// Split top-bottom (new pane appears below)
    case vertical
}

/// Select (focus) a tmux pane. Returns success/failure.
public struct SelectTmuxPane: CommandSpec, Equatable {
    public typealias Response = CommandResponseMessage

    public init() { }

    public var commandType: CommandType {
        .selectTmuxPane(self)
    }
}

/// Select (switch to) a tmux window. Returns success/failure.
/// The window target is specified via the `paneId` field of the `CommandMessage`,
/// using the format "sessionName:windowIndex".
public struct SelectTmuxWindow: CommandSpec, Equatable {
    public typealias Response = CommandResponseMessage

    public init() { }

    public var commandType: CommandType {
        .selectTmuxWindow(self)
    }
}

/// Send raw bytes (e.g., mouse escape sequences) to a tmux pane. Fire-and-forget.
public struct SendRawInput: CommandSpec, Equatable {
    public typealias Response = CommandResponseMessage

    /// Base64-encoded raw bytes to send directly to tmux via `send-keys -H`
    public let dataBase64: String

    public init(data: Data) {
        self.dataBase64 = data.base64EncodedString()
    }

    public var data: Data? {
        Data(base64Encoded: dataBase64)
    }

    public var commandType: CommandType {
        .sendRawInput(self)
    }
}

/// One file in a `SendDroppedFiles` payload — original filename plus base64-encoded bytes.
/// Used for both Finder file drops and Cmd+V image pastes (an image paste is
/// shipped as a single synthetic `DroppedFile`).
public struct DroppedFile: Codable, Sendable, Equatable {
    /// The original filename as it appeared in Finder. The host saves to a
    /// per-drop subdirectory of `$TMPDIR` so collisions across drops can't
    /// clobber each other; the filename itself is preserved so Claude Code (or
    /// any other in-pane reader) sees a human-readable path.
    public let name: String

    /// Base64-encoded file bytes.
    public let dataBase64: String

    public init(name: String, data: Data) {
        self.name = name
        self.dataBase64 = data.base64EncodedString()
    }

    public var data: Data? {
        Data(base64Encoded: dataBase64)
    }
}

/// Forward a Finder file drop from a Mac viewer to a remote Mac host. The
/// host saves each file to `$TMPDIR/ctrlx-drop-<UUID>/<name>`, joins the
/// resolved paths into a shell-escaped string, and pastes the result into
/// the target tmux pane via `tmux load-buffer` + `paste-buffer -p` so apps
/// that have enabled bracketed-paste mode see it as a paste event.
public struct SendDroppedFiles: CommandSpec, Equatable {
    public typealias Response = CommandResponseMessage

    /// Maximum total raw bytes a viewer should send across all files in one
    /// drop. The shared budget includes both Base64 layers and E2EE overhead.
    public static let maxRawBytes = RelayPayloadLimits.maxDroppedFilesRawBytes

    /// The dropped files in the order the user dropped them.
    public let files: [DroppedFile]

    public let expectedAgent: AgentImageTarget?

    public init(files: [DroppedFile], expectedAgent: AgentImageTarget? = nil) {
        self.files = files
        self.expectedAgent = expectedAgent
    }

    public var commandType: CommandType {
        .sendDroppedFiles(self)
    }
}

/// Create a new tmux window in an existing session. Returns success/failure.
/// On success, the response's `paneId` field contains the new window's first pane ID.
public struct CreateTmuxWindow: CommandSpec, Equatable {
    public typealias Response = CommandResponseMessage

    /// The session name to create the window in
    public let sessionName: String

    /// Optional working directory for the new window
    public let workingDirectory: String?

    /// Explicit agent launch, resolved by the Host's plugin registry. Never send
    /// this to a Host that has not advertised supportsAgentWindowLaunch.
    public let pluginID: String?

    /// Optional Provider selected on the Host. `nil` uses the Host default.
    public let providerID: String?
    public let resourceSessionID: UUID?
    /// Optional explicit tmux window name (requires `supportsExtendedRemoteLaunch`).
    public let windowName: String?
    /// Optional Git worktree to prepare on the Host before launching (requires `supportsExtendedRemoteLaunch`).
    public let worktree: ForkAgentSession.Worktree?
    /// Optional extra CLI arguments forwarded to the launched Agent (requires `supportsExtendedRemoteLaunch`).
    public let extraArgs: [String]?
    /// Optional validated model & effort applied additively at launch time.
    public let modelSelection: AgentModelSelection?

    public init(
        sessionName: String,
        workingDirectory: String? = nil,
        pluginID: String? = nil,
        providerID: String? = nil,
        resourceSessionID: UUID? = nil,
        windowName: String? = nil,
        worktree: ForkAgentSession.Worktree? = nil,
        extraArgs: [String]? = nil,
        modelSelection: AgentModelSelection? = nil
    ) {
        self.sessionName = sessionName
        self.workingDirectory = workingDirectory
        self.pluginID = pluginID
        self.providerID = providerID
        self.resourceSessionID = resourceSessionID
        self.windowName = windowName
        self.worktree = worktree
        self.extraArgs = extraArgs
        self.modelSelection = modelSelection
    }

    public func inResourceSession(_ id: UUID?) -> Self {
        .init(
            sessionName: sessionName,
            workingDirectory: workingDirectory,
            pluginID: pluginID,
            providerID: providerID,
            resourceSessionID: id,
            windowName: windowName,
            worktree: worktree,
            extraArgs: extraArgs,
            modelSelection: modelSelection
        )
    }

    public var commandType: CommandType {
        .createTmuxWindow(self)
    }
}

/// Capture plain text from a remote pane (bounded to Relay payload limits).
/// Requires `supportsRemotePaneCapture`.
public struct CaptureTmuxPane: CommandSpec, Equatable {
    public typealias Response = CommandResponseMessage

    public static let defaultMaximumBytes = 192 * 1_024

    public let scrollback: Bool
    public let maximumBytes: Int?

    public init(scrollback: Bool = false, maximumBytes: Int? = nil) {
        self.scrollback = scrollback
        self.maximumBytes = maximumBytes
    }

    public var commandType: CommandType {
        .captureTmuxPane(self)
    }
}

/// Switch active tmux session and Host sidebar selection to `sessionName`.
/// Requires `supportsRemoteSessionSelect`.
public struct SelectTmuxSession: CommandSpec, Equatable {
    public typealias Response = CommandResponseMessage

    public let sessionName: String

    public init(sessionName: String) {
        self.sessionName = sessionName
    }

    public var commandType: CommandType {
        .selectTmuxSession(self)
    }
}

/// Check running processes in a tmux window or session, for close confirmation.
/// Returns process info in the response's `runningProcesses` field.
public struct CheckRunningProcesses: CommandSpec, Equatable {
    public typealias Response = CommandResponseMessage

    /// What to check for running processes
    public enum Target: Codable, Sendable, Equatable {
        /// Check processes in a single window (window ID e.g. "session:0")
        case window(String)
        /// Check processes in an entire session
        case session(String)
    }

    public let target: Target

    public init(target: Target) {
        self.target = target
    }

    public var commandType: CommandType {
        .checkRunningProcesses(self)
    }
}

/// Kill (close) a tmux window. Returns success/failure.
public struct KillTmuxWindow: CommandSpec, Equatable {
    public typealias Response = CommandResponseMessage

    /// The window target (e.g. "session:0")
    public let windowId: String
    /// When true, skips automatic archiving of closed Agent tabs. Optional for older peers.
    public let skipArchive: Bool?
    /// Optional note attached when archiving closed Agent tabs. Optional for older peers.
    public let archiveNote: String?
    /// Optional exact pane count required in tmux before killing the window atomically (#3).
    public let expectedPaneCount: Int?
    /// Optional exact set of confirmed tmux pane runtime IDs (e.g. `["%0", "%1"]`) required
    /// in tmux before killing the window atomically (#3). Optional for older peers.
    public let expectedPaneIDs: [String]?
    /// Optional Room source key identifying the caller's authoritative Room catalog (#2/#3).
    public let workspaceSourceKey: String?

    public init(
        windowId: String,
        skipArchive: Bool? = nil,
        archiveNote: String? = nil,
        expectedPaneCount: Int? = nil,
        expectedPaneIDs: [String]? = nil,
        workspaceSourceKey: String? = nil
    ) {
        self.windowId = windowId
        self.skipArchive = skipArchive
        self.archiveNote = archiveNote
        self.expectedPaneCount = expectedPaneCount
        self.expectedPaneIDs = expectedPaneIDs
        self.workspaceSourceKey = workspaceSourceKey
    }

    public var commandType: CommandType {
        .killTmuxWindow(self)
    }
}

/// Kill (close) a tmux session. Returns success/failure.
public struct KillTmuxSession: CommandSpec, Equatable {
    public typealias Response = CommandResponseMessage

    public let sessionName: String
    /// When true, skips automatic archiving of closed Agent tabs. Optional for older peers.
    public let skipArchive: Bool?
    /// Optional note attached when archiving closed Agent tabs. Optional for older peers.
    public let archiveNote: String?
    /// Optional set of confirmed tmux pane runtime IDs allowed to exist in the closing
    /// session before `kill-session` executes atomically (#3). Optional for older peers.
    public let expectedPaneIDs: [String]?
    /// Optional Room source key identifying the caller's authoritative Room catalog (#2/#3).
    public let workspaceSourceKey: String?

    public init(
        sessionName: String,
        skipArchive: Bool? = nil,
        archiveNote: String? = nil,
        expectedPaneIDs: [String]? = nil,
        workspaceSourceKey: String? = nil
    ) {
        self.sessionName = sessionName
        self.skipArchive = skipArchive
        self.archiveNote = archiveNote
        self.expectedPaneIDs = expectedPaneIDs
        self.workspaceSourceKey = workspaceSourceKey
    }

    public var commandType: CommandType {
        .killTmuxSession(self)
    }
}

/// Close a terminal tab only within the requested scope.
public struct CloseTerminalTab: CommandSpec, Equatable {
    public typealias Response = CommandResponseMessage

    public enum Scope: String, Codable, Sendable {
        case pane
        case window
        case session
    }

    public let sessionName: String
    public let windowID: String
    public let scope: Scope
    /// Specific tmux pane ID (e.g. `"%5"`) when `scope == .pane`. Optional for older peers.
    public let paneID: String?
    /// When true, Host atomically verifies the target window still has exactly one pane
    /// (`#{==:#{window_panes},1}`) before closing a window/session, preventing races that
    /// would kill another Room's pane sharing the physical window.
    public let requireSinglePane: Bool?
    /// Optional exact set of confirmed tmux pane runtime IDs required in the closing window
    /// before closing a window/session atomically (#3). Optional for older peers.
    public let expectedPaneIDs: [String]?
    /// Optional unified `WorkspaceRoom.id` that the closing pane must still belong to when
    /// closing from a Room workbench (#2/#3). Optional for older peers.
    public let expectedWorkspaceRoomID: UUID?
    /// When true, Host re-verifies right before physical close that the closing pane(s) are
    /// still unclaimed by any unified Room (#2/#3). Optional for older peers.
    public let requireUnclaimedMembership: Bool?
    /// Optional Room source key identifying the caller's authoritative Room catalog (#2/#3).
    public let workspaceSourceKey: String?
    /// When true, skips automatic archiving of closed Agent tabs. Optional for older peers.
    public let skipArchive: Bool?
    /// Optional note attached when archiving closed Agent tabs. Optional for older peers.
    public let archiveNote: String?

    public init(
        sessionName: String,
        windowID: String,
        scope: Scope,
        paneID: String? = nil,
        requireSinglePane: Bool? = nil,
        expectedPaneIDs: [String]? = nil,
        expectedWorkspaceRoomID: UUID? = nil,
        requireUnclaimedMembership: Bool? = nil,
        workspaceSourceKey: String? = nil,
        skipArchive: Bool? = nil,
        archiveNote: String? = nil
    ) {
        self.sessionName = sessionName
        self.windowID = windowID
        self.scope = scope
        self.paneID = paneID
        self.requireSinglePane = requireSinglePane
        self.expectedPaneIDs = expectedPaneIDs
        self.expectedWorkspaceRoomID = expectedWorkspaceRoomID
        self.requireUnclaimedMembership = requireUnclaimedMembership
        self.workspaceSourceKey = workspaceSourceKey
        self.skipArchive = skipArchive
        self.archiveNote = archiveNote
    }

    public var commandType: CommandType {
        .closeTerminalTab(self)
    }
}

/// Submit edited prompt content from a viewer. Returns success/failure.
public struct SubmitEditorContent: CommandSpec, Equatable {
    public typealias Response = CommandResponseMessage

    /// The edited content to write back to the temp file
    public let content: String
    /// The live editor request, never a recovered draft ID. Optional for older peers.
    public let expectedSessionID: UUID?

    public init(content: String, expectedSessionID: UUID? = nil) {
        self.content = content
        self.expectedSessionID = expectedSessionID
    }

    public var commandType: CommandType {
        .submitEditorContent(self)
    }
}

/// Cancel an active editor session from a viewer. Returns success/failure.
public struct CancelEditorSession: CommandSpec, Equatable {
    public typealias Response = CommandResponseMessage
    public let expectedSessionID: UUID?

    public init(expectedSessionID: UUID? = nil) {
        self.expectedSessionID = expectedSessionID
    }

    public var commandType: CommandType {
        .cancelEditorSession(self)
    }
}

// MARK: - Command Types

/// A clipboard paste, not a sequence of typed keys. The Host owns paste-mode
/// detection so late-joining Viewers need not have seen DECSET 2004.
public struct PasteTerminalText: CommandSpec, Equatable {
    public typealias Response = CommandResponseMessage

    public static let maximumUTF8Bytes = 64 * 1_024
    public let text: String

    public init(text: String) {
        self.text = text
    }

    public var commandType: CommandType {
        .pasteTerminalText(self)
    }
}

/// Commands that can be sent from viewer to host, with their associated data.
/// This enum is the wire format - it's what gets encoded and sent over the network.
/// Each case holds its corresponding CommandSpec struct.
public enum CommandType: Codable, Sendable, Equatable {
    case trustAgentHooks(TrustAgentHooks)
    case agentModelControls(AgentModelControls)
    case setAgentModelShortcuts(SetAgentModelShortcuts)
    case readDashboard(ReadDashboard)
    /// Check the fixed Host-owned CtrlX app update feed now.
    case checkCtrlXAppUpdate(CheckCtrlXAppUpdate)
    /// Install the Host's verified CtrlX app update.
    case installCtrlXAppUpdate(InstallCtrlXAppUpdate)
    case manageAgentWorkflows(ManageAgentWorkflows)
    case manageAgentSchedules(ManageAgentSchedules)
    case manageWorkspaceRooms(ManageWorkspaceRooms)
    case manageOrbieChat(ManageOrbieChat)
    case manageAgentChat(ManageAgentChat)
    /// Send keystrokes to a tmux pane
    case sendKeystroke(SendKeystroke)
    /// Paste one complete clipboard payload without synthesizing Enter keys.
    case pasteTerminalText(PasteTerminalText)
    /// Automatically open a collapsed Codex question queue after host validation.
    case expandCodexQuestions(ExpandCodexQuestions)
    /// Cancel current operation (Ctrl+C)
    case cancelOperation(CancelOperation)
    /// Start streaming terminal output
    case startTerminalStream(StartTerminalStream)
    /// Stop streaming terminal output
    case stopTerminalStream(StopTerminalStream)
    /// Create a new tmux session
    case createTmuxSession(CreateTmuxSession)
    /// Browse/complete directories without creating a session or reading files.
    case listSessionDirectories(ListRoomDirectories)
    case createSessionDirectory(CreateRoomDirectory)
    case prepareSessionWorktree(PrepareRoomWorktree)
    case browseFiles(BrowseFiles)
    case browseBrowser(BrowseBrowser)
    case browseSimulator(BrowseSimulator)
    case controlSimulator(ControlSimulator)
    case manageRoomNotes(ManageRoomNotes)
    case manageArchivedAgents(ManageArchivedAgents)
    case resourceTab(ResourceTabRequest)
    case openPaneSimulator(OpenPaneSimulator)
    case closeSimulator(CloseSimulator)
    /// Resize a tmux pane
    case resizeTmuxPane(ResizeTmuxPane)
    /// Set the shared terminal-window layout for a tmux session
    case setSharedTerminalLayout(SetSharedTerminalLayout)
    case moveAgentTab(MoveAgentTab)
    case editSessionTabLayout(EditRoomTabLayout)
    /// Set yolo mode (auto-approve permissions) for a pane
    case setYoloMode(SetYoloMode)
    /// Mark a session as handled (user has seen it)
    case markHandled(MarkHandled)
    /// Rename a tmux session on the host
    case renameTmuxSession(RenameTmuxSession)
    /// Set a custom description for a tmux session (applied to all panes)
    case setSessionDescription(SetSessionDescription)
    /// Set a custom color dot for a tmux session
    case setSessionColor(SetSessionColor)
    /// Set a custom emoji icon for a tmux session
    case setSessionEmoji(SetSessionEmoji)
    /// Pin or unpin a room across devices
    case setSessionPinned(SetSessionPinned)
    /// Set (or clear) a manual state override for a tmux session
    case setSessionState(SetSessionState)
    /// Rename a tmux window (shown in the tab)
    case setWindowName(SetWindowName)
    /// Retry syncing the active Agent session title without renaming the tmux window
    case syncAgentSessionTitle(SyncAgentSessionTitle)
    /// Reorder tmux windows inside a session
    case moveTmuxWindows(MoveTmuxWindows)
    /// Split a tmux pane
    case splitTmuxPane(SplitTmuxPane)
    /// Select (focus) a tmux pane
    case selectTmuxPane(SelectTmuxPane)
    /// Select (switch to) a tmux window
    case selectTmuxWindow(SelectTmuxWindow)
    /// Select (switch to) a tmux session / room
    case selectTmuxSession(SelectTmuxSession)
    /// Capture plain text output from a tmux pane (bounded to Relay payload limits)
    case captureTmuxPane(CaptureTmuxPane)
    /// Create a new tmux window in a session
    case createTmuxWindow(CreateTmuxWindow)
    case prepareAgentFork(PrepareAgentFork)
    case forkAgentSession(ForkAgentSession)
    case retryAgentHandoffDelivery(RetryAgentHandoffDelivery)
    case restartAgentSession(RestartAgentSession)
    case recoverWorkspacePane(RecoverWorkspacePane)
    /// Submit edited prompt content from a viewer
    case submitEditorContent(SubmitEditorContent)
    /// Cancel an active editor session from a viewer
    case cancelEditorSession(CancelEditorSession)
    /// Send raw bytes (mouse escape sequences) to a tmux pane
    case sendRawInput(SendRawInput)
    /// Check running processes in a window or session (for close confirmation)
    case checkRunningProcesses(CheckRunningProcesses)
    /// Kill (close) a tmux window
    case killTmuxWindow(KillTmuxWindow)
    /// Kill (close) a tmux session
    case killTmuxSession(KillTmuxSession)
    case closeTerminalTab(CloseTerminalTab)
    /// Forward a Finder file drop or Cmd+V image paste from a Mac viewer; host
    /// saves the bytes to `$TMPDIR` and pastes the resolved paths into the
    /// target tmux pane via tmux's bracketed-paste buffer.
    case sendDroppedFiles(SendDroppedFiles)

    // MARK: - Convenience Factory Methods

    /// Create a sendKeystroke command from an array of keys
    public static func sendKeystroke(_ keys: [TmuxKey]) -> CommandType {
        .sendKeystroke(SendKeystroke(keys))
    }

    /// Create a cancelOperation command
    public static var cancelOperation: CommandType {
        .cancelOperation(CancelOperation())
    }

    /// Create a startTerminalStream command
    public static var startTerminalStream: CommandType {
        .startTerminalStream(StartTerminalStream())
    }

    /// Create a stopTerminalStream command
    public static var stopTerminalStream: CommandType {
        .stopTerminalStream(StopTerminalStream())
    }

    /// Create a resizeTmuxPane command.
    public static func resizeTmuxPane(
        width: Int,
        height: Int,
        userInitiated: Bool? = nil
    ) -> CommandType {
        .resizeTmuxPane(ResizeTmuxPane(
            width: width,
            height: height,
            userInitiated: userInitiated
        ))
    }

    /// Create a createTmuxSession command
    public static func createTmuxSession(
        sessionName: String,
        width: Int,
        height: Int,
        workingDirectory: String? = nil,
        configDir: String? = nil,
        pluginID: String = AgentLaunchDefaults.pluginID
    ) -> CommandType {
        .createTmuxSession(CreateTmuxSession(
            sessionName: sessionName,
            width: width,
            height: height,
            workingDirectory: workingDirectory,
            configDir: configDir,
            pluginID: pluginID
        ))
    }

    /// Create a setYoloMode command
    public static func setYoloMode(enabled: Bool) -> CommandType {
        .setYoloMode(SetYoloMode(enabled: enabled))
    }

    /// Create a markHandled command
    public static var markHandled: CommandType {
        .markHandled(MarkHandled())
    }

    /// Create a renameTmuxSession command
    public static func renameTmuxSession(sessionName: String, newName: String) -> CommandType {
        .renameTmuxSession(RenameTmuxSession(sessionName: sessionName, newName: newName))
    }

    /// Create a setSessionDescription command
    public static func setSessionDescription(sessionName: String, description: String?) -> CommandType {
        .setSessionDescription(SetSessionDescription(sessionName: sessionName, description: description))
    }

    /// Create a setSessionColor command
    public static func setSessionColor(sessionName: String, color: RoomColor?) -> CommandType {
        .setSessionColor(SetSessionColor(sessionName: sessionName, color: color))
    }

    /// Create a setSessionEmoji command
    public static func setSessionEmoji(sessionName: String, emoji: String?) -> CommandType {
        .setSessionEmoji(SetSessionEmoji(sessionName: sessionName, emoji: emoji))
    }

    /// Create a setSessionPinned command
    public static func setSessionPinned(
        sessionName: String,
        pinned: Bool,
        resourceSessionID: UUID? = nil
    ) -> CommandType {
        .setSessionPinned(SetSessionPinned(sessionName: sessionName, pinned: pinned, resourceSessionID: resourceSessionID))
    }

    /// Create a setSessionState command
    public static func setSessionState(sessionName: String, state: CLIRoomState?) -> CommandType {
        .setSessionState(SetSessionState(sessionName: sessionName, state: state))
    }

    /// Create a setWindowName command
    public static func setWindowName(
        windowId: String,
        name: String,
        expectedAgentTarget: AgentSessionControlTarget? = nil
    ) -> CommandType {
        .setWindowName(SetWindowName(windowId: windowId, name: name, expectedAgentTarget: expectedAgentTarget))
    }

    /// Create a syncAgentSessionTitle command
    public static func syncAgentSessionTitle(
        windowId: String,
        expectedTitle: String,
        target: AgentSessionControlTarget
    ) -> CommandType {
        .syncAgentSessionTitle(SyncAgentSessionTitle(windowId: windowId, expectedTitle: expectedTitle, target: target))
    }

    /// Create a moveTmuxWindows command
    public static func moveTmuxWindows(sessionName: String, windowIds: [String]) -> CommandType {
        .moveTmuxWindows(MoveTmuxWindows(sessionName: sessionName, windowIds: windowIds))
    }

    /// Create a splitTmuxPane command
    public static func splitTmuxPane(direction: SplitDirection) -> CommandType {
        .splitTmuxPane(SplitTmuxPane(direction: direction))
    }

    /// Create a selectTmuxPane command
    public static var selectTmuxPane: CommandType {
        .selectTmuxPane(SelectTmuxPane())
    }

    /// Create a selectTmuxWindow command
    public static var selectTmuxWindow: CommandType {
        .selectTmuxWindow(SelectTmuxWindow())
    }

    /// Create a createTmuxWindow command
    public static func createTmuxWindow(sessionName: String, workingDirectory: String? = nil) -> CommandType {
        .createTmuxWindow(CreateTmuxWindow(sessionName: sessionName, workingDirectory: workingDirectory))
    }

    /// Create a submitEditorContent command
    public static func submitEditorContent(content: String) -> CommandType {
        .submitEditorContent(SubmitEditorContent(content: content))
    }

    /// Create a cancelEditorSession command
    public static var cancelEditorSession: CommandType {
        .cancelEditorSession(CancelEditorSession())
    }

    /// Create a sendRawInput command
    public static func sendRawInput(data: Data) -> CommandType {
        .sendRawInput(SendRawInput(data: data))
    }

    /// Create a sendDroppedFiles command
    public static func sendDroppedFiles(_ files: [DroppedFile]) -> CommandType {
        .sendDroppedFiles(SendDroppedFiles(files: files))
    }

    /// Create a checkRunningProcesses command
    public static func checkRunningProcesses(target: CheckRunningProcesses.Target) -> CommandType {
        .checkRunningProcesses(CheckRunningProcesses(target: target))
    }

    /// Create a killTmuxWindow command
    public static func killTmuxWindow(windowId: String) -> CommandType {
        .killTmuxWindow(KillTmuxWindow(windowId: windowId))
    }

    /// Create a killTmuxSession command
    public static func killTmuxSession(sessionName: String) -> CommandType {
        .killTmuxSession(KillTmuxSession(sessionName: sessionName))
    }
}

// MARK: - Response Requirements

public extension CommandType {
    /// Admission policy shared by the Host's I/O queue and the Viewer's sender.
    var usesFileRequestQueue: Bool {
        switch self {
        case .trustAgentHooks,
             .prepareAgentFork,
             .forkAgentSession,
             .retryAgentHandoffDelivery,
             .restartAgentSession,
             .recoverWorkspacePane,
             .agentModelControls,
             .setWindowName,
             .syncAgentSessionTitle,
             .moveAgentTab,
             .editSessionTabLayout,
             .setAgentModelShortcuts,
             .readDashboard,
             .checkCtrlXAppUpdate,
             .installCtrlXAppUpdate,
             .manageAgentWorkflows,
             .manageAgentSchedules,
             .manageWorkspaceRooms,
             .manageRoomNotes,
             .manageArchivedAgents,
             .killTmuxWindow,
             .killTmuxSession,
             .closeTerminalTab,
             .manageOrbieChat,
             .manageAgentChat,
             .browseFiles,
             .captureTmuxPane,
             .createSessionDirectory,
             .prepareSessionWorktree: true
        case let .createTmuxSession(spec): spec.worktree != nil
        case let .createTmuxWindow(spec): spec.worktree != nil
        default: false
        }
    }

    /// Read-only directory listings use a dedicated queue on both Viewer and Host
    /// so hung mounts cannot exhaust the shared `fileRequests` budget.
    var usesDirectoryRequestQueue: Bool {
        if case .listSessionDirectories = self {
            true
        } else {
            false
        }
    }

    /// Whether the host should send a `CommandResponseMessage` after executing.
    /// Most commands require a response; high-frequency fire-and-forget commands
    /// (e.g. keystrokes) return `false` to avoid wasting bandwidth.
    var requiresResponse: Bool {
        switch self {
        case let .sendKeystroke(spec):
            spec.acknowledgeCompletion == true
        case .sendRawInput,
             .stopTerminalStream:
            false
        default:
            true
        }
    }
}

// MARK: - Command Message

/// A command sent from viewer to host via the relay server
public struct CommandMessage: Codable, Sendable, Identifiable {
    public let id: UUID
    public let paneId: String
    public private(set) var command: CommandType
    public let timestamp: Date
    public let knownResponseID: String?
    public let readLifetimeMilliseconds: Int?

    /// Optional, capability-gated identity for terminal input, layout/selection, close and source-bound Files.
    /// Window actions compare server/window identity, independently of the active pane.
    /// Captured with the queue/action, never inferred from a recycled runtime ID.
    public let expectedWorkspacePane: WorkspacePaneIdentity?

    public init(
        id: UUID = UUID(),
        paneId: String,
        command: CommandType,
        timestamp: Date = Date(),
        expectedWorkspacePane: WorkspacePaneIdentity? = nil,
        knownResponseID: String? = nil,
        readLifetimeMilliseconds: Int? = nil
    ) {
        self.id = id
        self.paneId = paneId
        self.command = command
        self.timestamp = timestamp
        self.knownResponseID = knownResponseID
        self.readLifetimeMilliseconds = readLifetimeMilliseconds
        self.expectedWorkspacePane = expectedWorkspacePane
    }

    public func withCommand(_ command: CommandType) -> CommandMessage {
        var copy = self
        copy.command = command
        return copy
    }
}

// MARK: - Command Response

/// Info about a running process, sent from host to viewer for close confirmation.
public struct RunningProcessInfo: Codable, Sendable, Equatable {
    public let paneIndex: Int
    public let name: String
    public let isForeground: Bool

    public init(paneIndex: Int, name: String, isForeground: Bool) {
        self.paneIndex = paneIndex
        self.name = name
        self.isForeground = isForeground
    }
}

/// Response to a command execution
public struct CommandResponseMessage: Codable, Sendable {
    public let unchangedResponseID: String?
    public let responseGeneratedAt: Date?
    public let commandId: UUID
    public let success: Bool
    public let error: String?
    /// Optional pane ID returned by commands that create or affect panes
    public let paneId: String?
    /// Authoritative tmux session name returned by `createTmuxSession` / `createTmuxWindow`.
    public let sessionName: String?
    /// Whether `createTmuxSession` created a new session (`true`) or reused an existing one (`false` with `ifMissing`).
    public let sessionCreated: Bool?
    /// Authoritative window identifier (`session:index`) returned by `createTmuxWindow`.
    public let windowId: String?
    /// Authoritative tmux stable window identifier (`@N`) returned by `createTmuxWindow`.
    public let tmuxWindowId: String?
    /// Authoritative window name returned by `createTmuxWindow`.
    public let windowName: String?
    /// Authoritative window index returned by `createTmuxWindow`.
    public let windowIndex: Int?
    /// Bounded plain text returned by `captureTmuxPane`.
    public let capturedText: String?
    /// Whether `capturedText` was truncated to fit Relay payload limits.
    public let capturedTruncated: Bool?
    /// Incarnation captured by session creation, before any delayed response.
    public let createdPaneScope: WorkspaceIdentityScope?
    /// Host-assigned layout and revision, captured by a shared-layout commit.
    public let sharedTerminalLayout: SharedTerminalLayout?
    /// Running processes returned by `checkRunningProcesses` command
    public let runningProcesses: [RunningProcessInfo]?
    public let directoryListing: RoomDirectoryListing?
    public let createdDirectory: String?
    public let forkPreparation: AgentForkPreparation?
    public let sessionWorktree: AgentForkWorktree?
    public private(set) var fileBrowser: FileBrowserResponse?
    public let browser: RemoteBrowserResponse?
    public let simulator: RemoteSimulatorResponse?
    public let simulatorControl: RemoteSimulatorControlResponse?
    public let roomNotes: RoomNotesReply?
    public let archivedAgents: ArchivedAgentsReply?
    public let resourceTab: ResourceTabResponse?
    public let simulatorTab: RemoteSimulatorTab?
    public let dashboard: DashboardSnapshot?
    /// Host-owned CtrlX app update state, when this command changed it.
    public let ctrlXAppUpdate: CtrlXAppUpdateState?
    public let agentWorkflow: AgentWorkflowResponse?
    public let agentSchedule: AgentScheduleResponse?
    public let workspaceRooms: WorkspaceRoomsResponse?
    public let orbieChat: OrbieChatResponse?
    public let agentChat: AgentChatResponse?
    public let agentModels: AgentModelSnapshot?
    public let agentModelShortcuts: AgentModelShortcutInitialization?
    public let agentModelShortcutPreferences: AgentModelShortcutPreferences?
    /// Missing on older Hosts; command success alone does not confirm new approval.
    public let agentHookTrust: AgentHookTrustResult?
    /// Explicit confirmation of a requested refresh; older peers omit this field.
    public let agentHooksRefreshed: Bool?
    /// True only after the Host sent the opener or already handled this queue.
    /// Missing on older Hosts; a generic success is not an acknowledgement.
    public let codexQuestionsHandled: Bool?
    /// The tab rename succeeded, but the native Agent title could not be synchronized.
    public let agentSessionRenameWarning: String?
    /// Structured feedback for secondary Agent session title synchronization.
    public let agentSessionRenameFeedback: AgentSessionRenameFeedback?

    public init(
        commandId: UUID,
        success: Bool,
        error: String? = nil,
        paneId: String? = nil,
        sessionName: String? = nil,
        sessionCreated: Bool? = nil,
        windowId: String? = nil,
        tmuxWindowId: String? = nil,
        windowName: String? = nil,
        windowIndex: Int? = nil,
        capturedText: String? = nil,
        capturedTruncated: Bool? = nil,
        createdPaneScope: WorkspaceIdentityScope? = nil,
        sharedTerminalLayout: SharedTerminalLayout? = nil,
        runningProcesses: [RunningProcessInfo]? = nil,
        directoryListing: RoomDirectoryListing? = nil,
        createdDirectory: String? = nil,
        forkPreparation: AgentForkPreparation? = nil,
        sessionWorktree: AgentForkWorktree? = nil,
        fileBrowser: FileBrowserResponse? = nil,
        browser: RemoteBrowserResponse? = nil,
        simulator: RemoteSimulatorResponse? = nil,
        simulatorControl: RemoteSimulatorControlResponse? = nil,
        simulatorTab: RemoteSimulatorTab? = nil,
        resourceTab: ResourceTabResponse? = nil,
        roomNotes: RoomNotesReply? = nil,
        archivedAgents: ArchivedAgentsReply? = nil,
        dashboard: DashboardSnapshot? = nil,
        ctrlXAppUpdate: CtrlXAppUpdateState? = nil,
        agentWorkflow: AgentWorkflowResponse? = nil,
        agentSchedule: AgentScheduleResponse? = nil,
        workspaceRooms: WorkspaceRoomsResponse? = nil,
        orbieChat: OrbieChatResponse? = nil,
        agentChat: AgentChatResponse? = nil,
        agentModels: AgentModelSnapshot? = nil,
        agentModelShortcuts: AgentModelShortcutInitialization? = nil,
        agentModelShortcutPreferences: AgentModelShortcutPreferences? = nil,
        agentHookTrust: AgentHookTrustResult? = nil,
        agentHooksRefreshed: Bool? = nil,
        codexQuestionsHandled: Bool? = nil,
        agentSessionRenameWarning: String? = nil,
        agentSessionRenameFeedback: AgentSessionRenameFeedback? = nil,
        unchangedResponseID: String? = nil,
        responseGeneratedAt: Date? = nil
    ) {
        self.unchangedResponseID = unchangedResponseID
        self.responseGeneratedAt = responseGeneratedAt
        self.commandId = commandId
        self.success = success
        self.error = error
        self.paneId = paneId
        self.sessionName = sessionName
        self.sessionCreated = sessionCreated
        self.windowId = windowId
        self.tmuxWindowId = tmuxWindowId
        self.windowName = windowName
        self.windowIndex = windowIndex
        self.capturedText = capturedText
        self.capturedTruncated = capturedTruncated
        self.createdPaneScope = createdPaneScope
        self.sharedTerminalLayout = sharedTerminalLayout
        self.runningProcesses = runningProcesses
        self.directoryListing = directoryListing
        self.createdDirectory = createdDirectory
        self.forkPreparation = forkPreparation
        self.sessionWorktree = sessionWorktree
        self.fileBrowser = fileBrowser
        self.browser = browser
        self.simulator = simulator
        self.simulatorControl = simulatorControl
        self.simulatorTab = simulatorTab
        self.roomNotes = roomNotes
        self.archivedAgents = archivedAgents
        self.resourceTab = resourceTab
        self.dashboard = dashboard
        self.ctrlXAppUpdate = ctrlXAppUpdate
        self.agentWorkflow = agentWorkflow
        self.agentSchedule = agentSchedule
        self.workspaceRooms = workspaceRooms
        self.orbieChat = orbieChat
        self.agentChat = agentChat
        self.agentModels = agentModels
        self.agentModelShortcuts = agentModelShortcuts
        self.agentModelShortcutPreferences = agentModelShortcutPreferences
        self.agentHookTrust = agentHookTrust
        self.agentHooksRefreshed = agentHooksRefreshed
        self.codexQuestionsHandled = codexQuestionsHandled
        self.agentSessionRenameWarning = agentSessionRenameWarning
        self.agentSessionRenameFeedback = agentSessionRenameFeedback
    }

    public static func success(for commandId: UUID, paneId: String? = nil) -> CommandResponseMessage {
        CommandResponseMessage(commandId: commandId, success: true, paneId: paneId)
    }

    public static func success(
        for commandId: UUID,
        runningProcesses: [RunningProcessInfo]
    ) -> CommandResponseMessage {
        CommandResponseMessage(commandId: commandId, success: true, runningProcesses: runningProcesses)
    }

    public static func failure(for commandId: UUID, error: String) -> CommandResponseMessage {
        CommandResponseMessage(commandId: commandId, success: false, error: error)
    }

    public func withFileBrowser(_ fileBrowser: FileBrowserResponse?) -> CommandResponseMessage {
        var copy = self
        copy.fileBrowser = fileBrowser
        return copy
    }
}
