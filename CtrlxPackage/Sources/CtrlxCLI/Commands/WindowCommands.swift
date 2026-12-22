import ArgumentParser
import Foundation

struct ListWindowsCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "list-windows",
        abstract: "List windows in current/specified session"
    )

    @OptionGroup var options: GlobalOptions

    func run() throws {
        var params: [String: JSONValue] = [:]
        if let session = options.room {
            params["session_id"] = .string(session)
        } else if let pane = options.pane ?? options.callingPaneId {
            params["pane_id"] = .string(pane)
        }
        let response = try executeRequest(method: "window.list", params: params, options: options)
        if options.json {
            printResponse(response, json: true)
        } else if
            let result = response.result,
            case let .array(windows) = result["windows"] {
            for window in windows {
                if
                    case let .object(obj) = window,
                    case let .string(id) = obj["id"],
                    case let .string(name) = obj["name"],
                    case let .int(paneCount) = obj["pane_count"] {
                    let active = obj["is_active"]?.boolValue == true ? " *" : ""
                    print("\(id)\t\(name)\t\(paneCount) panes\(active)")
                }
            }
        }
    }
}

struct NewWindowCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "new-window",
        abstract: "Create window in current/specified session"
    )

    @Option(name: .long, help: "Working directory for the new window (defaults to $HOME)") var path: String?

    @Option(name: .long, help: "tmux window name (tab label). Defaults to auto-generated 'terminal N'.") var name: String?

    @Option(name: .long, help: "Optional Agent plugin ID to launch in the new window") var plugin: String?

    @Option(name: .long, help: "Optional Provider ID for the selected plugin") var provider: String?

    @Option(name: .customLong("resource-session"), help: "Optional Resource Room UUID to bind the new window to") var resourceSession: String?

    @OptionGroup var options: GlobalOptions

    func run() throws {
        var params: [String: JSONValue] = [:]
        if let session = options.room {
            params["session_id"] = .string(session)
        } else if let pane = options.pane ?? options.callingPaneId {
            params["pane_id"] = .string(pane)
        }
        if let path {
            params["path"] = .string(hostPathParameter(path, options: options))
        }
        if let name {
            params["name"] = .string(name)
        }
        if let plugin {
            params["plugin_id"] = .string(plugin)
        }
        if let provider {
            params["provider_id"] = .string(provider)
        }
        if let resourceSession {
            guard UUID(uuidString: resourceSession) != nil else {
                throw ValidationError("--resource-session must be a UUID.")
            }
            params["resource_session_id"] = .string(resourceSession)
        }
        let response = try executeRequest(method: "window.create", params: params, options: options, timeoutSeconds: 60)
        if options.json {
            printResponse(response, json: true)
        } else if
            let result = response.result,
            case let .string(id) = result["id"] {
            print("Created window: \(id)")
        }
    }
}

struct SelectWindowCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "select-window",
        abstract: "Switch to a window"
    )

    @Argument(help: "Window ID (session:index)") var id: String

    @OptionGroup var options: GlobalOptions

    func run() throws {
        let response = try executeRequest(
            method: "window.select",
            params: ["window_id": .string(id)],
            options: options
        )
        printResponse(response, json: options.json)
    }
}

struct RenameWindowCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "rename-window",
        abstract: "Rename a window's tab label (and optionally sync the active Agent conversation title)",
        discussion: """
        Sets the tmux window name (the tab label). Pass --sync-agent to also
        synchronize the verified active Agent conversation title via the Agent
        Session Control Plane (native control first, bounded TUI fallback).
        Tab renaming always succeeds independently of Agent sync; inspect
        `agent_sync` in the output to see whether native sync applied.
        """
    )

    @Argument(help: "Window ID (session:index or @window)") var id: String

    @Argument(help: "New window name") var name: String

    @Flag(name: .customLong("sync-agent"), help: "Also sync the active verified Agent conversation title") var syncAgent = false

    @Option(name: .customLong("expected-conversation"), help: "Optional expected native conversation ID when using --sync-agent") var expectedConversation: String?

    @Option(name: .customLong("expected-runtime"), help: "Optional expected Agent runtime ID when using --sync-agent") var expectedRuntime: String?

    @OptionGroup var options: GlobalOptions

    func run() throws {
        if !syncAgent, expectedConversation != nil || expectedRuntime != nil {
            throw ValidationError("--expected-conversation and --expected-runtime require --sync-agent.")
        }
        var params: [String: JSONValue] = [
            "window_id": .string(id),
            "name": .string(name),
        ]
        if syncAgent {
            params["sync_agent"] = .bool(true)
        }
        if let expectedConversation, !expectedConversation.isEmpty {
            params["expected_conversation_id"] = .string(expectedConversation)
        }
        if let expectedRuntime, !expectedRuntime.isEmpty {
            params["expected_runtime_id"] = .string(expectedRuntime)
        }
        let response = try executeRequest(
            method: "window.set_name",
            params: params,
            options: options,
            timeoutSeconds: syncAgent ? 25 : nil
        )
        if options.json {
            printResponse(response, json: true)
        } else if response.ok {
            print("Renamed window \(id) to \(name).")
            if
                case let .object(sync) = response.result?["agent_sync"],
                let outcome = sync["outcome"]?.stringValue {
                let detail = sync["message"]?.stringValue.map { " (\($0))" } ?? ""
                print("Agent title sync: \(outcome)\(detail)")
            }
        }
    }
}

struct CloseWindowCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "close-window",
        abstract: "Close a window"
    )

    @Argument(help: "Window ID (session:index)") var id: String

    @OptionGroup var options: GlobalOptions

    func run() throws {
        let response = try executeRequest(
            method: "window.close",
            params: ["window_id": .string(id)],
            options: options
        )
        printResponse(response, json: options.json)
    }
}

struct MoveTabCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "move-tab",
        abstract: "Move an Agent tab (window) to another existing room or a new room"
    )

    @Argument(help: "Window ID (session:index or @window)") var windowID: String
    @Option(name: .customLong("to-room"), help: "Destination room name or UUID") var toRoom: String?
    @Option(name: .customLong("new-room"), help: "Create a new destination room with this name") var newRoom: String?
    @OptionGroup var options: GlobalOptions

    func run() throws {
        guard (toRoom != nil) != (newRoom != nil) else {
            throw ValidationError("Specify exactly one of --to-room or --new-room.")
        }
        var params: [String: JSONValue] = ["window_id": .string(windowID)]
        if let toRoom {
            params["to_room"] = .string(toRoom)
        }
        if let newRoom {
            params["new_room"] = .string(newRoom)
        }
        let response = try executeRequest(method: "window.move_to_room", params: params, options: options, timeoutSeconds: 30)
        printResponse(response, json: options.json)
    }
}

struct ReorderWindowsCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "reorder-windows",
        abstract: "Reorder tmux windows inside a room"
    )

    @Argument(help: "Ordered list of window IDs") var windowIDs: [String]
    @OptionGroup var options: GlobalOptions

    func run() throws {
        guard let sessionID = options.room, !sessionID.isEmpty else {
            throw ValidationError("Specify --room <name>.")
        }
        guard !windowIDs.isEmpty else {
            throw ValidationError("Provide at least one window ID.")
        }
        let response = try executeRequest(
            method: "window.reorder",
            params: ["session_id": .string(sessionID), "window_ids": .array(windowIDs.map(JSONValue.string))],
            options: options,
            timeoutSeconds: 30
        )
        printResponse(response, json: options.json)
    }
}
