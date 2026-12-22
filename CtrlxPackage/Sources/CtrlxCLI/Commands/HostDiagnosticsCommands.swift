import ArgumentParser
import Foundation

struct HostsCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "hosts", abstract: "Read local and paired Host connection/workspace diagnostics", subcommands: [HostsListCommand.self, HostsWorkspaceCommand.self, HostsReconnectCommand.self])
}

struct HostsReconnectCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "reconnect", abstract: "Trigger an immediate reconnect attempt for a paired remote Host")
    @Argument(help: "Paired Host pair ID from `ctrlx hosts list`") var pairID: String
    @OptionGroup var options: GlobalOptions

    func run() throws {
        try rejectRemoteHost(options, command: "hosts reconnect")
        let response = try executeRequest(method: "host.reconnect", params: ["pair_id": .string(pairID)], options: options, timeoutSeconds: 30)
        printResponse(response, json: options.json)
    }
}

struct HostsListCommand: LocalRPCCommand {
    static let configuration = CommandConfiguration(commandName: "list", abstract: "List Host pair IDs and connection state; no connections are changed")
    @OptionGroup var options: GlobalOptions
    var method: String {
        "host.list"
    }

    func parameters() throws -> [String: JSONValue] {
        try rejectRemoteHost(options, command: "hosts list")
        guard options.pane == nil, options.room == nil, options.window == nil else { throw ValidationError("List Hosts before selecting a workspace target.") }
        return [:]
    }
}

struct HostsWorkspaceCommand: LocalRPCCommand {
    static let configuration = CommandConfiguration(commandName: "workspace", abstract: "Read the App's retained Room/Tab/pane/recovery snapshot for one Host")
    @Argument(help: "local, or an exact pair ID from hosts list") var host = "local"
    @OptionGroup var options: GlobalOptions
    var method: String {
        "host.workspace"
    }

    func parameters() throws -> [String: JSONValue] {
        try rejectRemoteHost(options, command: "hosts workspace")
        guard !host.isEmpty, options.pane == nil, options.window == nil else { throw ValidationError("Use a Host pair ID, optionally --room; raw pane IDs are not cross-Host targets.") }
        var p: [String: JSONValue] = ["host": .string(host)]
        if let room = options.room {
            p["room"] = .string(room)
        }
        return p
    }
}
