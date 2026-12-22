import ArgumentParser
import Foundation

struct ListPanesCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "list-panes",
        abstract: "List panes in current window"
    )

    @OptionGroup var options: GlobalOptions

    func run() throws {
        var params: [String: JSONValue] = [:]
        if let window = options.window {
            params["window_id"] = .string(window)
        } else if let pane = options.pane ?? options.callingPaneId {
            params["pane_id"] = .string(pane)
        }
        let response = try executeRequest(method: "pane.list", params: params, options: options)
        if options.json {
            printResponse(response, json: true)
        } else if
            let result = response.result,
            case let .array(panes) = result["panes"] {
            for pane in panes {
                if
                    case let .object(obj) = pane,
                    case let .string(id) = obj["id"],
                    case let .int(width) = obj["width"],
                    case let .int(height) = obj["height"] {
                    let active = obj["is_active"]?.boolValue == true ? " *" : ""
                    let cwd = obj["cwd"]?.stringValue ?? ""
                    print("\(id)\t\(width)x\(height)\t\(cwd)\(active)")
                }
            }
        }
    }
}

struct SplitPaneCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "split-pane",
        abstract: "Split pane (left/right/up/down, default: right)"
    )

    @Argument(help: "Split direction: left, right, up, down") var direction = "right"

    @Option(name: .long, help: "Working directory for the new pane (defaults to $HOME)") var path: String?

    @Option(
        name: .long,
        help: "Run this command/shell as the new pane's process instead of the default shell."
    ) var shell: String?

    @Option(name: .customLong("size-fraction"), help: "Optional split size fraction (0.1–0.9)") var sizeFraction: Double?

    @OptionGroup var options: GlobalOptions

    func run() throws {
        if let sizeFraction, !(0.1...0.9).contains(sizeFraction) {
            throw ValidationError("--size-fraction must be between 0.1 and 0.9.")
        }
        var params: [String: JSONValue] = ["direction": .string(direction)]
        if let pane = options.pane ?? options.callingPaneId {
            params["pane_id"] = .string(pane)
        }
        if let path {
            params["path"] = .string(hostPathParameter(path, options: options))
        }
        if let shell {
            params["shell"] = .string(shell)
        }
        if let sizeFraction {
            params["size_fraction"] = .double(sizeFraction)
        }
        let response = try executeRequest(method: "pane.split", params: params, options: options)
        if options.json {
            printResponse(response, json: true)
        } else if
            let result = response.result,
            case let .string(id) = result["id"] {
            print("Created pane: \(id)")
        }
    }
}

struct SelectPaneCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "select-pane",
        abstract: "Focus a pane"
    )

    @Argument(help: "Pane ID") var id: String

    @OptionGroup var options: GlobalOptions

    func run() throws {
        let response = try executeRequest(
            method: "pane.select",
            params: ["pane_id": .string(id)],
            options: options
        )
        printResponse(response, json: options.json)
    }
}

struct CapturePaneCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "capture-pane",
        abstract: "Print recent pane output as plain text",
        discussion: """
        Surfaces `tmux capture-pane -p` for scripts that want to read pane content
        (grep a build log, assert on a test output, wait for a specific line).
        Without --pane, defaults to the calling pane via $TMUX_PANE.
        """
    )

    @Flag(name: .long, help: "Include the entire scrollback history, not just the visible region") var scrollback = false

    @OptionGroup var options: GlobalOptions

    func run() throws {
        var params: [String: JSONValue] = [:]
        if let pane = options.pane ?? options.callingPaneId {
            params["pane_id"] = .string(pane)
        }
        if scrollback {
            params["scrollback"] = .bool(true)
        }
        let response = try executeRequest(method: "pane.capture", params: params, options: options)
        if options.json {
            printResponse(response, json: true)
        } else if
            let result = response.result,
            case let .string(content) = result["content"] {
            // Print without an extra trailing newline — tmux's capture-pane
            // already includes one per visible row.
            print(content, terminator: "")
        }
    }
}

struct SetProgressCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "set-progress",
        abstract: "Set the sidebar progress bar for a pane",
        discussion: """
        Overrides the per-pane progress bar that the host normally derives from
        `OSC 9;4` sequences emitted by terminal programs. The override syncs
        through the same path as the OSC value, so every connected viewer
        (host sidebar, Mac viewer, iOS) sees the same bar.

        Accepted values:
          0–100          Determinate percentage (blue bar)
          indeterminate  Animated scanner (blue, no specific percentage)
          warning        Full yellow warning bar
          error          Full red error bar
          clear / none   Clear the bar

        Targeting:
          --pane PANE   Target a specific pane by tmux pane ID (e.g. %3)
          (none)        Defaults to the calling pane via $TMUX_PANE

        A subsequent `OSC 9;4` sequence on the same pane overrides whatever the
        CLI set, and a subsequent CLI `set-progress` call overrides whatever
        the OSC sequence put there — the most-recent update wins.
        """
    )

    @Argument(help: "Progress value: 0–100, 'indeterminate', 'warning', 'error', or 'clear'/'none'.") var value: String

    @OptionGroup var options: GlobalOptions

    func run() throws {
        var params: [String: JSONValue] = ["value": .string(value)]
        if let pane = options.pane ?? options.callingPaneId {
            params["pane_id"] = .string(pane)
        }
        let response = try executeRequest(
            method: "pane.set_progress",
            params: params,
            options: options
        )
        if options.json {
            printResponse(response, json: true)
        } else if response.ok {
            let normalized = value.lowercased()
            switch normalized {
            case "clear",
                 "none":
                print("Cleared pane progress.")
            case "warning":
                print("Set pane progress to warning.")
            case "error":
                print("Set pane progress to error.")
            case "indeterminate":
                print("Set pane progress to indeterminate.")
            default:
                // Mirror the server-side parser: accept "75" or "75%" so the
                // confirmation message stays specific when users copy a value
                // that includes the percent sign.
                let stripped = value.hasSuffix("%") ? String(value.dropLast()) : value
                if let int = Int(stripped) {
                    print("Set pane progress to \(int)%.")
                } else {
                    print("Set pane progress.")
                }
            }
        }
    }
}

struct SetLayoutCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "set-layout",
        abstract: "Apply a tmux pane layout preset (e.g. tiled, even-horizontal, main-vertical) or layout string"
    )

    @Argument(help: "tmux layout name or layout checksum string") var layout: String
    @OptionGroup var options: GlobalOptions

    func run() throws {
        let target: String
        if let window = options.window, !window.isEmpty {
            target = window
        } else if let room = options.room, !room.isEmpty {
            target = room
        } else if let pane = options.pane ?? options.callingPaneId, !pane.isEmpty {
            target = pane
        } else {
            throw ValidationError("Specify --window, --room, or --pane (or run inside tmux).")
        }
        let response = try executeRequest(
            method: "pane.set_layout",
            params: ["target": .string(target), "layout": .string(layout)],
            options: options,
            timeoutSeconds: 30
        )
        printResponse(response, json: options.json)
    }
}

struct ResizePaneCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "resize-pane",
        abstract: "Resize a pane's tmux window dimensions (columns x rows)"
    )

    @Option(name: .long, help: "Width in columns (> 0)") var width: Int
    @Option(name: .long, help: "Height in rows (> 0)") var height: Int
    @OptionGroup var options: GlobalOptions

    func run() throws {
        guard width > 0, height > 0 else {
            throw ValidationError("--width and --height must be positive integers.")
        }
        var params: [String: JSONValue] = ["width": .int(width), "height": .int(height)]
        if let pane = options.pane ?? options.callingPaneId {
            params["pane_id"] = .string(pane)
        }
        let response = try executeRequest(method: "pane.resize", params: params, options: options, timeoutSeconds: 30)
        printResponse(response, json: options.json)
    }
}

struct PaneProcessesCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "pane-processes",
        abstract: "List foreground and background processes running in a pane's window"
    )

    @OptionGroup var options: GlobalOptions

    func validate() throws {
        if options.window != nil, options.pane != nil {
            throw ValidationError("Specify either --window or --pane, not both.")
        }
    }

    func run() throws {
        var params: [String: JSONValue] = [:]
        if let window = options.window, !window.isEmpty {
            params["window_id"] = .string(window)
        } else if let pane = options.pane ?? options.callingPaneId {
            params["pane_id"] = .string(pane)
        }
        let response = try executeRequest(method: "pane.processes", params: params, options: options, timeoutSeconds: 30)
        printResponse(response, json: options.json)
    }
}
