import ArgumentParser
import Foundation

struct ListProjectsCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "list-projects",
        abstract: "List projects discovered by enabled agents on the host"
    )

    @OptionGroup var options: GlobalOptions

    func run() throws {
        let response = try executeRequest(method: "project.list", options: options)
        if options.json {
            printResponse(response, json: true)
        } else if
            let result = response.result,
            case let .array(projects) = result["projects"] {
            for project in projects {
                if
                    case let .object(obj) = project,
                    case let .string(name) = obj["name"],
                    case let .string(path) = obj["path"] {
                    print("\(name)\t\(path)")
                } else {
                    let warning = "warning: skipping project entry missing 'name' or 'path'\n"
                    FileHandle.standardError.write(Data(warning.utf8))
                }
            }
        }
    }
}

struct StartProjectCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "start-project",
        abstract: "Start a new tmux session for a project and run an agent (default: Codex)"
    )

    @Argument(help: "Project path (the directory to run the agent in)") var path: String

    @Argument(parsing: .postTerminator, help: "Agent launch arguments replacing its defaults (pass after `--`)") var extraArgs: [String] = []

    @Option(name: .customLong("agent"), help: "Agent plugin ID, e.g. codex or claude-code") var pluginID = "codex"

    @Option(name: .long, help: "Optional Provider ID for the selected plugin") var provider: String?

    @Option(name: .long, help: "Optional Git worktree name to create before launching") var worktree: String?

    @Option(name: .customLong("expected-head"), help: "Expected Git HEAD commit SHA when using --worktree") var expectedHead: String?

    @Flag(name: .customLong("allow-uncommitted"), help: "Allow dirty working tree when creating --worktree") var allowUncommitted = false

    @Option(name: .long, help: "Optional tab name for the first window") var name: String?

    @OptionGroup var options: GlobalOptions

    func run() throws {
        if worktree != nil, expectedHead?.isEmpty ?? true {
            throw ValidationError("--worktree requires --expected-head <commit-sha>.")
        }
        if expectedHead != nil || allowUncommitted, worktree == nil {
            throw ValidationError("--expected-head and --allow-uncommitted require --worktree.")
        }
        let expandedPath = hostPathParameter(path, options: options)
        var params: [String: JSONValue] = ["path": .string(expandedPath), "plugin_id": .string(pluginID)]
        if !extraArgs.isEmpty {
            params["args"] = .array(extraArgs.map { .string($0) })
        }
        if let provider, !provider.isEmpty {
            params["provider_id"] = .string(provider)
        }
        if let worktree, let expectedHead {
            params["worktree"] = .object([
                "name": .string(worktree),
                "expected_head": .string(expectedHead),
                "allow_uncommitted": .bool(allowUncommitted),
            ])
        }
        if let name, !name.isEmpty {
            params["name"] = .string(name)
        }
        if let room = options.room, !room.isEmpty {
            params["room"] = .string(room)
        }
        let response = try executeRequest(method: "project.start", params: params, options: options, timeoutSeconds: 60)
        if options.json {
            printResponse(response, json: true)
        } else if
            let result = response.result,
            case let .string(id) = result["id"] {
            print("Started session: \(id)")
        }
    }
}
