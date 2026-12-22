import ArgumentParser
import Foundation

struct ListRoomsCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "list-rooms",
        abstract: "List all rooms",
        aliases: ["list-sessions"]
    )

    @OptionGroup var options: GlobalOptions

    func run() throws {
        let response = try executeRequest(method: "session.list", options: options)
        if options.json {
            printResponse(response, json: true)
        } else if
            let result = response.result,
            case let .array(sessions) = result["sessions"] {
            for session in sessions {
                if
                    case let .object(obj) = session,
                    case let .string(name) = obj["name"],
                    case let .int(windowCount) = obj["window_count"] {
                    let attached = obj["is_attached"]?.boolValue == true ? " (attached)" : ""
                    print("\(name)\t\(windowCount) windows\(attached)")
                }
            }
        }
    }
}

struct NewRoomCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "new-room",
        abstract: "Create a new room",
        aliases: ["new-session"]
    )

    @Option(name: .long, help: "Room name") var name: String?

    @Option(name: .long, help: "Working directory for the new room (defaults to $HOME)") var path: String?

    @Option(name: .long, help: "Custom title to display for the room in the sidebar") var title: String?

    @Option(
        name: .long,
        help: "Sidebar color: red, orange, yellow, green, blue, purple, pink, gray"
    ) var color: String?

    @Flag(
        name: .long,
        help: "If a room with --name already exists, return its info instead of creating a new one"
    ) var ifMissing = false

    @Option(name: .long, help: "Optional Agent plugin ID to launch (e.g. codex, claude-code)") var plugin: String?

    @Option(name: .long, help: "Optional Provider ID for the selected plugin") var provider: String?

    @Option(name: .long, help: "Optional Git worktree name to create before launching") var worktree: String?

    @Option(name: .customLong("expected-head"), help: "Expected Git HEAD commit SHA when using --worktree") var expectedHead: String?

    @Flag(name: .customLong("allow-uncommitted"), help: "Allow dirty working tree when creating --worktree") var allowUncommitted = false

    @Option(name: .long, help: "Sidebar emoji icon for the new room") var emoji: String?

    @Flag(name: .long, help: "Pin the new room in the sidebar") var pinned = false

    @Flag(name: .customLong("require-agent"), help: "Fail instead of opening a bare shell if the Agent cannot launch") var requireAgent = false

    @OptionGroup var options: GlobalOptions

    func run() throws {
        if ifMissing, name == nil {
            throw ValidationError("--if-missing requires --name to know what to look for")
        }
        if worktree != nil, expectedHead?.isEmpty ?? true {
            throw ValidationError("--worktree requires --expected-head <commit-sha>.")
        }
        if expectedHead != nil || allowUncommitted, worktree == nil {
            throw ValidationError("--expected-head and --allow-uncommitted require --worktree.")
        }
        var params: [String: JSONValue] = [:]
        if let name {
            params["name"] = .string(name)
        }
        if let path {
            params["path"] = .string(hostPathParameter(path, options: options))
        }
        if let title {
            params["title"] = .string(title)
        }
        if let color {
            params["color"] = .string(color)
        }
        if ifMissing {
            params["if_missing"] = .bool(true)
        }
        if let plugin {
            params["plugin_id"] = .string(plugin)
        }
        if let provider {
            params["provider_id"] = .string(provider)
        }
        if let worktree, let expectedHead {
            params["worktree"] = .object([
                "name": .string(worktree),
                "expected_head": .string(expectedHead),
                "allow_uncommitted": .bool(allowUncommitted),
            ])
        }
        if let emoji {
            params["emoji"] = .string(emoji)
        }
        if pinned {
            params["pinned"] = .bool(true)
        }
        if requireAgent {
            params["require_agent"] = .bool(true)
        }
        let response = try executeRequest(method: "session.create", params: params, options: options, timeoutSeconds: 60)
        if options.json {
            printResponse(response, json: true)
        } else if
            let result = response.result,
            case let .string(id) = result["id"] {
            let created = result["created"]?.boolValue ?? true
            print(created ? "Created room: \(id)" : "Room already exists: \(id)")
        }
    }
}

struct SelectRoomCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "select-room",
        abstract: "Switch to a room",
        aliases: ["select-session"]
    )

    @Argument(help: "Room ID") var id: String

    @OptionGroup var options: GlobalOptions

    func run() throws {
        let response = try executeRequest(
            method: "session.select",
            params: ["session_id": .string(id)],
            options: options
        )
        printResponse(response, json: options.json)
    }
}

struct CurrentRoomCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "current-room",
        abstract: "Show active room",
        aliases: ["current-session"]
    )

    @OptionGroup var options: GlobalOptions

    func run() throws {
        let response = try executeRequest(method: "session.current", options: options)
        if options.json {
            printResponse(response, json: true)
        } else if
            let result = response.result,
            case let .string(name) = result["name"] {
            print(name)
        }
    }
}

struct CloseRoomCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "close-room",
        abstract: "Close a room",
        aliases: ["close-session"]
    )

    @Argument(help: "Room ID") var id: String

    @OptionGroup var options: GlobalOptions

    func run() throws {
        let response = try executeRequest(
            method: "session.close",
            params: ["session_id": .string(id)],
            options: options
        )
        printResponse(response, json: options.json)
    }
}

struct SetTitleCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "set-title",
        abstract: "Set a custom title shown for a room in the sidebar",
        discussion: """
        Titles always apply to a whole room — every window in the session
        renders the same title. Persisted as the tmux user option
        `@ctrlx-description` so it survives app restarts. Pass an empty
        string to clear the title.

        Targeting:
          --room ROOM        the room to update
          --pane PANE        resolve the room owning this pane
          (none)             defaults to the calling pane's room via $TMUX_PANE

        To rename the tab label of a single window, use `ctrlx rename-window`.
        """
    )

    @Argument(help: "Title text. Pass an empty string (\"\") to clear.") var title: String

    @OptionGroup var options: GlobalOptions

    func run() throws {
        guard options.window == nil else {
            throw ValidationError("Titles apply at room scope; use --room or --pane (not --window).")
        }
        var params: [String: JSONValue] = ["title": .string(title)]
        if let session = options.room {
            params["session_id"] = .string(session)
        } else if let pane = options.pane ?? options.callingPaneId {
            params["pane_id"] = .string(pane)
        }
        let response = try executeRequest(
            method: "session.set_title",
            params: params,
            options: options
        )
        if options.json {
            printResponse(response, json: true)
        } else if response.ok {
            print(title.isEmpty ? "Cleared room title." : "Set room title.")
        }
    }
}

private func canonicalColorDisplayName(for raw: String) -> String? {
    switch raw.lowercased() {
    case "red": "Red"
    case "orange": "Orange"
    case "yellow": "Yellow"
    case "green": "Green"
    case "blue": "Blue"
    case "purple",
         "violet": "Purple"
    case "pink",
         "magenta": "Pink"
    case "gray",
         "grey": "Gray"
    default: nil
    }
}

struct SetColorCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "set-color",
        abstract: "Set a custom color shown next to a room in the sidebar",
        discussion: """
        Colors always apply to a whole room — every window in the session
        renders the same dot. Persisted as the tmux user option
        `@ctrlx-color` so it survives app restarts. Pass an empty string
        or "none" to clear the color.

        Valid colors: red, orange, yellow, green, blue, purple, pink, gray.

        Targeting:
          --room ROOM        the room to update
          --pane PANE        resolve the room owning this pane
          (none)             defaults to the calling pane's room via $TMUX_PANE
        """
    )

    @Argument(help: "Color name. Pass an empty string (\"\") or \"none\" to clear.") var color: String

    @OptionGroup var options: GlobalOptions

    func run() throws {
        // Pass an empty string when the user requested to clear so the API
        // treats it consistently with `set-title`.
        let normalized: String
        if color.lowercased() == "none" || color.isEmpty {
            normalized = ""
        } else {
            normalized = color
        }
        guard options.window == nil else {
            throw ValidationError("Colors apply at room scope; use --room or --pane (not --window).")
        }
        var params: [String: JSONValue] = ["color": .string(normalized)]
        if let session = options.room {
            params["session_id"] = .string(session)
        } else if let pane = options.pane ?? options.callingPaneId {
            params["pane_id"] = .string(pane)
        }
        let response = try executeRequest(
            method: "session.set_color",
            params: params,
            options: options
        )
        if options.json {
            printResponse(response, json: true)
        } else if response.ok {
            if normalized.isEmpty {
                print("Cleared room color.")
            } else {
                // Falls back to the raw value when the server accepted a name
                // we don't recognise locally. Aliases (violet → Purple, etc.)
                // are normalized so confirmation matches what the app shows.
                let displayName = canonicalColorDisplayName(for: normalized) ?? normalized
                print("Set room color to \(displayName).")
            }
        }
    }
}

struct SetEmojiCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "set-emoji",
        abstract: "Set a custom emoji icon shown next to a room in the sidebar",
        discussion: """
        Emoji always apply to a whole room — every window in the session
        renders the same icon. Persisted as the tmux user option
        `@ctrlx-emoji` so it survives app restarts. Pass an empty string
        or "none" to clear the emoji.

        Accepts either:
          • An emoji character directly (e.g. "🚀", "🐛")
          • A name or keyword (e.g. "rocket", "bug", "trash",
            "smiling face with heart-eyes")

        Names match CLDR keyword synonyms too, so "trash" resolves 🗑️ even
        though its Unicode name is WASTEBASKET. When a query matches multiple
        emoji the candidates are listed so you can rerun with a more specific
        one. Use `ctrlx find-emoji <query>` to browse matches without
        committing.

        Targeting:
          --room ROOM        the room to update
          --pane PANE        resolve the room owning this pane
          (none)             defaults to the calling pane's room via $TMUX_PANE
        """
    )

    @Argument(help: "Emoji character or name (e.g. \"🚀\", \"rocket\"). Pass an empty string (\"\") or \"none\" to clear.") var emoji: String

    @OptionGroup var options: GlobalOptions

    func run() throws {
        guard options.window == nil else {
            throw ValidationError("Emoji apply at room scope; use --room or --pane (not --window).")
        }
        let resolved = try Self.resolveEmoji(from: emoji)
        var params: [String: JSONValue] = ["emoji": .string(resolved.value)]
        if let session = options.room {
            params["session_id"] = .string(session)
        } else if let pane = options.pane ?? options.callingPaneId {
            params["pane_id"] = .string(pane)
        }
        let response = try executeRequest(
            method: "session.set_emoji",
            params: params,
            options: options
        )
        if options.json {
            printResponse(response, json: true)
        } else if response.ok {
            if resolved.value.isEmpty {
                print("Cleared room emoji.")
            } else if let resolvedName = resolved.resolvedName {
                print("Set room emoji to \(resolved.value) (\(resolvedName)).")
            } else {
                print("Set room emoji to \(resolved.value).")
            }
        }
    }

    /// Outcome of parsing the argument: an empty `value` means "clear",
    /// a populated `value` is the string to persist, and `resolvedName` is set
    /// only when we looked up the emoji by name so the confirmation can echo it.
    struct Resolved {
        let value: String
        let resolvedName: String?
    }

    static func resolveEmoji(from input: String) throws -> Resolved {
        if input.isEmpty || input.lowercased() == "none" {
            return Resolved(value: "", resolvedName: nil)
        }
        // Direct emoji input — keep the existing fast path so users who paste
        // the character still get the original behavior. Require every scalar
        // to be emoji-ish (emoji, variation selector, or ZWJ joiner) so a
        // name typo containing one stray emoji like "rocekt 🚀" still falls
        // through to the lookup path instead of being persisted verbatim.
        if isEntirelyEmoji(input) {
            return Resolved(value: input, resolvedName: nil)
        }
        // Fall back to name/description lookup.
        let matches = EmojiNameLookup.search(query: input)
        switch matches.count {
        case 0:
            throw ValidationError(
                "\"\(input)\" doesn't match any emoji. Pass the emoji character itself, an empty string to clear, or try `ctrlx find-emoji \(input)` to search."
            )
        case 1:
            let match = matches[0]
            return Resolved(value: match.emoji, resolvedName: match.name.lowercased())
        default:
            var message = "\"\(input)\" matches multiple emoji — be more specific:\n"
            let preview = matches.prefix(20)
            for match in preview {
                message += "  \(match.emoji)  \(match.name.lowercased())\n"
            }
            if matches.count > preview.count {
                message += "  …and \(matches.count - preview.count) more (try `ctrlx find-emoji \(input)`).\n"
            }
            throw ValidationError(message)
        }
    }

    /// True when every scalar in `input` is either an emoji or a glue scalar
    /// (variation selector or ZWJ) used inside emoji sequences — i.e. the
    /// whole string is a sequence of emoji characters with no surrounding
    /// text. Allows multi-scalar emoji (skin tones, ZWJ sequences like
    /// 👨‍🚀, flags, ❤️) through the fast path while routing anything mixed
    /// with prose ("rocket 🚀", "fire fox") to the name lookup.
    private static func isEntirelyEmoji(_ input: String) -> Bool {
        guard !input.isEmpty else { return false }
        return input.unicodeScalars.allSatisfy { scalar in
            scalar.properties.isEmoji
                || scalar.properties.isVariationSelector
                || scalar == "\u{200D}"
        }
    }
}

struct FindEmojiCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "find-emoji",
        abstract: "Search for emoji by name or keyword",
        discussion: """
        Looks up emoji by their display name or CLDR keyword synonyms, so common
        words work even when they aren't the formal Unicode name — e.g. "trash"
        finds 🗑️ (named WASTEBASKET). Every whitespace-separated word in the
        query must appear in the candidate's name or keywords (case-insensitive).

        Examples:
          ctrlx find-emoji rocket
          ctrlx find-emoji trash
          ctrlx find-emoji "smiling face"
          ctrlx find-emoji heart
        """
    )

    @Argument(help: "Search query (e.g. \"rocket\", \"smiling face\").") var query: String

    @Flag(name: .long, help: "Output as JSON") var json = false

    func run() throws {
        let matches = EmojiNameLookup.search(query: query)
        if matches.isEmpty {
            if json {
                // Scripted callers (`ctrlx find-emoji foo --json | jq ...`)
                // treat an empty array as "success, but no results", so emit
                // `[]` on stdout and exit 0. Interactive callers still get a
                // non-zero exit + stderr message so shell scripts can branch
                // on `if ctrlx find-emoji foo > /dev/null; then …`.
                print("[]")
                return
            }
            FileHandle.standardError.write(
                Data("No emoji matches \"\(query)\".\n".utf8)
            )
            throw ExitCode.failure
        }
        if json {
            let payload = matches.map { match in
                ["emoji": match.emoji, "name": match.name.lowercased()]
            }
            if
                let data = try? JSONEncoder().encode(payload),
                let str = String(data: data, encoding: .utf8) {
                print(str)
            }
        } else {
            for match in matches {
                print("\(match.emoji)  \(match.name.lowercased())")
            }
        }
    }
}

struct RoomStateCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "room-state",
        abstract: "Override the displayed state of a room in the sidebar",
        discussion: """
        Sets a synthetic state on the room's pane (or every pane in a target
        room). The override stays in place until cleared explicitly or until
        a Claude hook event for the same pane changes the underlying state.

        States: working, idle, waiting, clear
        Aliases: "waiting-for-input", "attention" (waiting); "none" (clear).
        """,
        aliases: ["session-state"]
    )

    @Argument(help: "State to apply: working, idle, waiting, or clear") var state: String

    @OptionGroup var options: GlobalOptions

    func run() throws {
        var params: [String: JSONValue] = ["state": .string(state)]
        if let pane = options.pane {
            params["pane_id"] = .string(pane)
        } else if let session = options.room {
            params["session_id"] = .string(session)
        } else if let pane = options.callingPaneId {
            params["pane_id"] = .string(pane)
        }
        let response = try executeRequest(
            method: "session.set_state",
            params: params,
            options: options
        )
        if options.json {
            printResponse(response, json: true)
        } else if
            let result = response.result,
            case let .int(applied) = result["applied_to"] {
            let canonical = Self.canonicalState(for: state)
            if applied == 0 {
                print("No matching panes found.")
            } else if canonical == "clear" {
                print("Cleared state on \(applied) pane(s).")
            } else {
                print("Set state '\(canonical)' on \(applied) pane(s).")
            }
        }
    }

    /// Maps the user-supplied state argument (and supported aliases) to the
    /// canonical name used in the sidebar so the success message stays in sync
    /// regardless of which alias or casing the caller typed.
    private static func canonicalState(for raw: String) -> String {
        switch raw.lowercased() {
        case "clear",
             "none":
            return "clear"
        case "working":
            return "working"
        case "idle":
            return "idle"
        case "waiting",
             "waiting-for-input",
             "attention":
            return "waiting"
        default:
            return raw.lowercased()
        }
    }
}

struct SetPinnedCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "set-pinned",
        abstract: "Pin or unpin a room across Mac and iOS",
        discussion: """
        Persists the pinned state as the tmux user option `@ctrlx-pinned`
        so the room stays surfaced in the Active section across Mac and iOS.

        Pass "on" / "true" / "1" to pin, or "off" / "false" / "0" to unpin.
        """
    )

    @Argument(help: "Pinned state: on/true/1 or off/false/0") var state: String

    @OptionGroup var options: GlobalOptions

    func run() throws {
        let pinned: Bool
        switch state.lowercased() {
        case "on",
             "true",
             "1",
             "yes":
            pinned = true
        case "off",
             "false",
             "0",
             "no",
             "clear",
             "none":
            pinned = false
        default:
            throw ValidationError("Invalid state '\(state)'. Use 'on' or 'off'.")
        }
        guard options.window == nil else {
            throw ValidationError("Pinning applies at room scope; use --room or --pane (not --window).")
        }
        var params: [String: JSONValue] = ["pinned": .bool(pinned)]
        if let session = options.room {
            params["session_id"] = .string(session)
        } else if let pane = options.pane ?? options.callingPaneId {
            params["pane_id"] = .string(pane)
        }
        let response = try executeRequest(
            method: "session.set_pinned",
            params: params,
            options: options
        )
        if options.json {
            printResponse(response, json: true)
        } else if response.ok {
            print(pinned ? "Pinned room." : "Unpinned room.")
        }
    }
}

struct RenameRoomCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "rename-room",
        abstract: "Rename a room (tmux session name)",
        aliases: ["rename-session"]
    )

    @Argument(help: "Current room/session name") var id: String
    @Argument(help: "New room/session name") var newName: String
    @OptionGroup var options: GlobalOptions

    func run() throws {
        guard !newName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw ValidationError("New room name cannot be empty.")
        }
        let response = try executeRequest(
            method: "session.rename",
            params: ["session_id": .string(id), "new_name": .string(newName)],
            options: options,
            timeoutSeconds: 30
        )
        if options.json {
            printResponse(response, json: true)
        } else if response.ok {
            print("Renamed room \(id) to \(newName).")
        }
    }
}

struct SetEnvCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "set-env",
        abstract: "Set or unset tmux session environment variables for a room"
    )

    @Argument(help: "KEY=VALUE to set, or KEY= / --unset KEY to remove") var assignments: [String] = []
    @Option(name: .long, parsing: .singleValue, help: "Environment variable name to unset (repeatable)") var unset: [String] = []
    @OptionGroup var options: GlobalOptions

    func run() throws {
        guard let sessionID = options.room, !sessionID.isEmpty else {
            throw ValidationError("Specify --room <name> to target a room's environment.")
        }
        var vars: [String: JSONValue] = [:]
        for entry in assignments {
            guard let eq = entry.firstIndex(of: "=") else {
                throw ValidationError("Invalid assignment '\(entry)'. Expected KEY=VALUE.")
            }
            let key = String(entry[..<eq])
            let value = String(entry[entry.index(after: eq)...])
            guard !key.isEmpty else { throw ValidationError("Environment variable key cannot be empty.") }
            vars[key] = .string(value)
        }
        for key in unset {
            guard !key.isEmpty else { throw ValidationError("Environment variable key cannot be empty.") }
            vars[key] = .null
        }
        guard !vars.isEmpty else {
            throw ValidationError("Provide at least one KEY=VALUE assignment or --unset KEY.")
        }
        let response = try executeRequest(
            method: "system.set_env",
            params: ["session_id": .string(sessionID), "vars": .object(vars)],
            options: options,
            timeoutSeconds: 30
        )
        printResponse(response, json: options.json)
    }
}

struct TabLayoutCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "tab-layout",
        abstract: "Edit Room tab order or folder groups (move|move-to-end|group|ungroup|move-group, or --file <json>)"
    )

    @Argument(help: "Optional action: move, move-to-end, group, ungroup, or move-group") var action: String?
    @Option(name: .long, help: "Local JSON file encoding EditRoomTabLayout") var file: String?
    @Option(name: .long, parsing: .singleValue, help: "Tab identifier: window:<uuid>, file:<uuid>, browser:<uuid>, or <uuid> (repeatable)") var tab: [String] = []
    @Option(name: .long, help: "Anchor tab for move / move-group (window|file|browser:<uuid>)") var before: String?
    @Option(name: .long, help: "Anchor tab for move-to-end (window|file|browser:<uuid>)") var after: String?
    @Option(name: .customLong("with"), parsing: .singleValue, help: "Target tab(s) to group with (repeatable)") var withTabs: [String] = []
    @Option(name: .customLong("group-membership"), help: "keep or leave") var groupMembership: String?
    @Option(name: .customLong("group-id"), help: "Optional group UUID for move-group") var groupID: String?
    @OptionGroup var options: GlobalOptions

    static func encodeRoomTabID(_ spec: String) throws -> JSONValue {
        let parts = spec.split(separator: ":", maxSplits: 1).map(String.init)
        let kind: String
        let rawUUID: String
        if parts.count == 2 {
            kind = parts[0].lowercased()
            rawUUID = parts[1]
        } else {
            kind = "window"
            rawUUID = spec
        }
        guard ["window", "file", "browser"].contains(kind), let uuid = UUID(uuidString: rawUUID) else {
            throw ValidationError("Invalid tab identifier '\(spec)'. Expected [window|file|browser:]<UUID>.")
        }
        return .object([kind: .object(["_0": .string(uuid.uuidString)])])
    }

    func buildRequestPayload() throws -> JSONValue {
        if let file {
            guard action == nil else {
                throw ValidationError("Provide either --file or a positional action, not both.")
            }
            let data = try Data(contentsOf: URL(fileURLWithPath: localCLIPath(file)))
            return try JSONDecoder().decode(JSONValue.self, from: data)
        }
        guard let action = action?.lowercased() else {
            throw ValidationError("Provide an action (move, move-to-end, group, ungroup, move-group) or --file <json>.")
        }
        guard let roomRaw = options.room, let sessionUUID = UUID(uuidString: roomRaw) else {
            throw ValidationError("Specify --room <room-UUID> for tab-layout \(action).")
        }
        if let groupMembership, !["keep", "leave"].contains(groupMembership.lowercased()) {
            throw ValidationError("--group-membership must be 'keep' or 'leave'.")
        }
        let editJSON: JSONValue
        switch action {
        case "move":
            guard let source = tab.first else { throw ValidationError("move requires --tab <tab-id>.") }
            var fields: [String: JSONValue] = try ["_0": Self.encodeRoomTabID(source)]
            if let before {
                fields["before"] = try Self.encodeRoomTabID(before)
            }
            if let groupMembership {
                fields["groupMembership"] = .string(groupMembership.lowercased())
            }
            editJSON = .object(["move": .object(fields)])
        case "move-to-end":
            guard let source = tab.first else { throw ValidationError("move-to-end requires --tab <tab-id>.") }
            var fields: [String: JSONValue] = try ["_0": Self.encodeRoomTabID(source)]
            if let after {
                fields["after"] = try Self.encodeRoomTabID(after)
            }
            if let groupMembership {
                fields["groupMembership"] = .string(groupMembership.lowercased())
            }
            editJSON = .object(["moveToEnd": .object(fields)])
        case "group":
            guard let source = tab.first, !withTabs.isEmpty else {
                throw ValidationError("group requires --tab <tab-id> and at least one --with <tab-id>.")
            }
            editJSON = try .object([
                "group": .object([
                    "_0": Self.encodeRoomTabID(source),
                    "with": .array(withTabs.map(Self.encodeRoomTabID)),
                ]),
            ])
        case "ungroup":
            guard let source = tab.first else { throw ValidationError("ungroup requires --tab <tab-id>.") }
            editJSON = try .object(["ungroup": .object(["_0": Self.encodeRoomTabID(source)])])
        case "move-group":
            guard !tab.isEmpty else { throw ValidationError("move-group requires at least one --tab <tab-id>.") }
            var fields: [String: JSONValue] = try ["_0": .array(tab.map(Self.encodeRoomTabID))]
            if let before {
                fields["before"] = try Self.encodeRoomTabID(before)
            }
            if let groupID {
                guard let uuid = UUID(uuidString: groupID) else { throw ValidationError("--group-id must be a valid UUID.") }
                fields["groupID"] = .string(uuid.uuidString)
            }
            editJSON = .object(["moveGroup": .object(fields)])
        default:
            throw ValidationError("Unknown tab-layout action '\(action)'. Use move, move-to-end, group, ungroup, or move-group.")
        }
        return .object([
            "sessionID": .string(sessionUUID.uuidString),
            "edit": editJSON,
        ])
    }

    func run() throws {
        let payload = try buildRequestPayload()
        let response = try executeRequest(
            method: "room.tab_layout",
            params: ["request": payload],
            options: options,
            timeoutSeconds: 30
        )
        printResponse(response, json: options.json)
    }
}

struct WorkbenchCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "workbench",
        abstract: "Configure or clear a room's shared split workbench layout (set-split | clear)"
    )

    @Argument(help: "Optional action: set-split or clear") var action: String?
    @Option(name: .customLong("left"), help: "Left-side stable window ID") var leftWindowID: String?
    @Option(name: .customLong("right"), parsing: .singleValue, help: "Right-side stable window ID (repeatable)") var rightWindowIDs: [String] = []
    @Option(
        name: [.customLong("ratio"), .customLong("split-ratio")],
        help: "Split ratio between 0.1 and 0.9 (default 0.5)"
    ) var splitRatio = 0.5
    @Flag(name: .long, help: "Clear the shared split workbench layout") var clear = false
    @OptionGroup var options: GlobalOptions

    func parameters() throws -> [String: JSONValue] {
        guard let sessionID = options.room, !sessionID.isEmpty else {
            throw ValidationError("Specify --room <name>.")
        }
        let loweredAction = action?.lowercased()
        if let loweredAction, loweredAction != "set-split" && loweredAction != "clear" {
            throw ValidationError("Unknown workbench action '\(loweredAction)'. Use set-split or clear.")
        }
        let isClear = clear || loweredAction == "clear"
        if isClear && loweredAction == "set-split" {
            throw ValidationError("Cannot combine set-split with --clear.")
        }
        var params: [String: JSONValue] = ["session_id": .string(sessionID)]
        if isClear {
            params["clear"] = .bool(true)
        } else {
            guard let leftWindowID, !leftWindowID.isEmpty else {
                throw ValidationError("Provide --left <window_id> or clear.")
            }
            guard (0.1...0.9).contains(splitRatio) else {
                throw ValidationError("--split-ratio must be between 0.1 and 0.9.")
            }
            params["left_window_id"] = .string(leftWindowID)
            params["right_window_ids"] = .array(rightWindowIDs.map(JSONValue.string))
            params["split_ratio"] = .double(splitRatio)
        }
        return params
    }

    func run() throws {
        let params = try parameters()
        let response = try executeRequest(method: "room.workbench_layout", params: params, options: options, timeoutSeconds: 30)
        printResponse(response, json: options.json)
    }
}
