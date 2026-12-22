import ArgumentParser
import Foundation

struct ResourcesCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "resources",
        abstract: "Inspect and manage shared Resource Tabs (files, browser, simulator)",
        subcommands: [
            ResourcesListCommand.self,
            ResourcesAgentsCommand.self,
            ResourcesOpenCommand.self,
            ResourcesSendPathCommand.self,
            ResourcesAuthorizeCommand.self,
            ResourcesRevokeCommand.self,
            ResourcesReturnControlCommand.self,
            ResourcesCloseRoomCommand.self,
        ]
    )
}

struct ResourcesListCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "list", abstract: "List shared Resource Tabs across Rooms")
    @OptionGroup var options: GlobalOptions

    func run() throws {
        var params: [String: JSONValue] = [:]
        if let room = options.room, !room.isEmpty {
            params["room"] = .string(room)
        }
        let response = try executeRequest(method: "resources.list", params: params, options: options, timeoutSeconds: 30)
        printResponse(response, json: options.json, method: "resources.list")
    }
}

private let validResourceKinds: Set = ["files", "browser", "simulator"]

private func resolveResourceRoomUUID(positional: String?, roomOption: String?) throws -> String {
    let pos = positional?.trimmingCharacters(in: .whitespacesAndNewlines)
    let opt = roomOption?.trimmingCharacters(in: .whitespacesAndNewlines)
    let resolved: String
    if let pos, !pos.isEmpty, let opt, !opt.isEmpty {
        guard pos.caseInsensitiveCompare(opt) == .orderedSame else {
            throw ValidationError("Specify either positional <room_uuid> or --room <uuid>, not conflicting values.")
        }
        resolved = opt
    } else if let opt, !opt.isEmpty {
        resolved = opt
    } else if let pos, !pos.isEmpty {
        resolved = pos
    } else {
        throw ValidationError("Specify --room <uuid> (or positional <room_uuid>).")
    }
    guard UUID(uuidString: resolved) != nil else {
        throw ValidationError("Expected a Resource Room UUID.")
    }
    return resolved
}

private func resolveResourceKind(_ raw: String) throws -> String {
    let normalized = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    guard validResourceKinds.contains(normalized) else {
        throw ValidationError("Resource kind must be files, browser, or simulator.")
    }
    return normalized
}

struct ResourcesAgentsCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "agents", abstract: "List eligible Agents for a Resource Room")
    @Argument(help: "Optional positional Resource Room UUID (alias for --room)") var roomID: String?
    @OptionGroup var options: GlobalOptions

    func parameters() throws -> [String: JSONValue] {
        let resolvedRoom = try resolveResourceRoomUUID(positional: roomID, roomOption: options.room)
        return ["room_id": .string(resolvedRoom)]
    }

    func run() throws {
        let response = try executeRequest(method: "resources.agents", params: parameters(), options: options, timeoutSeconds: 30)
        printResponse(response, json: options.json)
    }
}

struct ResourcesOpenCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "open", abstract: "Open a Resource Tab (files, browser, simulator) in a Resource Room")
    @Argument(help: "Resource kind (`files`, `browser`, `simulator`) or legacy positional Resource Room UUID") var targetOrKind: String?
    @Option(name: .long, help: "Resource kind: files, browser, or simulator") var kind: String?
    @Option(name: .long, help: "Optional initial path, URL, or simulator target") var location: String?
    @OptionGroup var options: GlobalOptions

    func parameters() throws -> [String: JSONValue] {
        let positional = targetOrKind?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedRoom: String
        let resolvedKind: String
        if let positional, !positional.isEmpty, validResourceKinds.contains(positional.lowercased()) {
            if let explicitKind = kind, !explicitKind.isEmpty, explicitKind.lowercased() != positional.lowercased() {
                throw ValidationError("Specify resource kind either positionally or with --kind, not conflicting values.")
            }
            resolvedKind = positional.lowercased()
            resolvedRoom = try resolveResourceRoomUUID(positional: nil, roomOption: options.room)
        } else {
            guard let explicitKind = kind, !explicitKind.isEmpty else {
                throw ValidationError("Specify resource kind (`files`, `browser`, or `simulator`) positionally or with --kind.")
            }
            resolvedKind = try resolveResourceKind(explicitKind)
            resolvedRoom = try resolveResourceRoomUUID(positional: positional, roomOption: options.room)
        }
        var params: [String: JSONValue] = [
            "room_id": .string(resolvedRoom),
            "kind": .string(resolvedKind),
        ]
        if let location, !location.isEmpty {
            params["location"] = .string(resolvedKind == "files" ? hostPathParameter(location, options: options) : location)
        }
        return params
    }

    func run() throws {
        let response = try executeRequest(method: "resources.open", params: parameters(), options: options, timeoutSeconds: 30)
        printResponse(response, json: options.json)
    }
}

struct ResourcesSendPathCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "send-path", abstract: "Send a file path from a Resource Tab to an authorized Agent")
    @Argument(help: "Optional positional Resource Room UUID (alias for --room)") var roomID: String?
    @Option(name: [.customLong("tab"), .customLong("tab-id")], help: "Resource Tab UUID") var tabID: String
    @Option(name: .long, help: "File path on the target Host") var path: String
    @Option(name: [.customLong("agent"), .customLong("agent-id")], help: "Target Agent ID") var agentID: String
    @OptionGroup var options: GlobalOptions

    func parameters() throws -> [String: JSONValue] {
        let resolvedRoom = try resolveResourceRoomUUID(positional: roomID, roomOption: options.room)
        guard UUID(uuidString: tabID) != nil else {
            throw ValidationError("--tab must be a UUID.")
        }
        return [
            "room_id": .string(resolvedRoom),
            "tab_id": .string(tabID),
            "path": .string(hostPathParameter(path, options: options)),
            "agent_id": .string(agentID),
        ]
    }

    func run() throws {
        let response = try executeRequest(
            method: "resources.send_path",
            params: parameters(),
            options: options,
            timeoutSeconds: 30
        )
        printResponse(response, json: options.json)
    }
}

struct ResourcesAuthorizeCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "authorize",
        abstract: "Authorize an Agent to control a Resource Tab (Tier 3B human-confirmed)"
    )
    @Argument(help: "Optional positional Resource Room UUID (alias for --room)") var roomID: String?
    @Option(name: [.customLong("tab"), .customLong("tab-id")], help: "Resource Tab UUID") var tabID: String
    @Option(name: .long, help: "Resource kind: files, browser, or simulator") var kind: String
    @Option(name: [.customLong("agent"), .customLong("agent-id")], help: "Agent ID to authorize") var agentID: String
    @OptionGroup var options: GlobalOptions

    func parameters() throws -> [String: JSONValue] {
        let resolvedRoom = try resolveResourceRoomUUID(positional: roomID, roomOption: options.room)
        guard UUID(uuidString: tabID) != nil else {
            throw ValidationError("--tab must be a UUID.")
        }
        let resolvedKind = try resolveResourceKind(kind)
        return [
            "room_id": .string(resolvedRoom),
            "tab_id": .string(tabID),
            "kind": .string(resolvedKind),
            "agent_id": .string(agentID),
        ]
    }

    func run() throws {
        let response = try executeRequest(
            method: "resources.authorize",
            params: parameters(),
            options: options,
            timeoutSeconds: 150
        )
        printResponse(response, json: options.json)
    }
}

struct ResourcesRevokeCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "revoke", abstract: "Revoke Agent authorization on a Resource Tab")
    @Argument(help: "Optional positional Resource Room UUID (alias for --room)") var roomID: String?
    @Option(name: [.customLong("tab"), .customLong("tab-id")], help: "Resource Tab UUID") var tabID: String
    @Option(name: .long, help: "Resource kind: files, browser, or simulator") var kind: String
    @OptionGroup var options: GlobalOptions

    func parameters() throws -> [String: JSONValue] {
        let resolvedRoom = try resolveResourceRoomUUID(positional: roomID, roomOption: options.room)
        guard UUID(uuidString: tabID) != nil else {
            throw ValidationError("--tab must be a UUID.")
        }
        let resolvedKind = try resolveResourceKind(kind)
        return ["room_id": .string(resolvedRoom), "tab_id": .string(tabID), "kind": .string(resolvedKind)]
    }

    func run() throws {
        let response = try executeRequest(
            method: "resources.revoke",
            params: parameters(),
            options: options,
            timeoutSeconds: 30
        )
        printResponse(response, json: options.json)
    }
}

struct ResourcesReturnControlCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "return-control", abstract: "Return interactive control of a Resource Tab to the Agent")
    @Argument(help: "Optional positional Resource Room UUID (alias for --room)") var roomID: String?
    @Option(name: [.customLong("tab"), .customLong("tab-id")], help: "Resource Tab UUID") var tabID: String
    @Option(name: .long, help: "Resource kind: files, browser, or simulator") var kind: String
    @OptionGroup var options: GlobalOptions

    func parameters() throws -> [String: JSONValue] {
        let resolvedRoom = try resolveResourceRoomUUID(positional: roomID, roomOption: options.room)
        guard UUID(uuidString: tabID) != nil else {
            throw ValidationError("--tab must be a UUID.")
        }
        let resolvedKind = try resolveResourceKind(kind)
        return ["room_id": .string(resolvedRoom), "tab_id": .string(tabID), "kind": .string(resolvedKind)]
    }

    func run() throws {
        let response = try executeRequest(
            method: "resources.return_control",
            params: parameters(),
            options: options,
            timeoutSeconds: 30
        )
        printResponse(response, json: options.json)
    }
}

struct ResourcesCloseRoomCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "close-room", abstract: "Close a Resource-only Room")
    @Argument(help: "Optional positional Resource Room UUID (alias for --room)") var roomID: String?
    @OptionGroup var options: GlobalOptions

    func parameters() throws -> [String: JSONValue] {
        let resolvedRoom = try resolveResourceRoomUUID(positional: roomID, roomOption: options.room)
        return ["room_id": .string(resolvedRoom)]
    }

    func run() throws {
        let response = try executeRequest(method: "resources.close_room", params: parameters(), options: options, timeoutSeconds: 30)
        printResponse(response, json: options.json)
    }
}
