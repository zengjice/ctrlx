import ArgumentParser
import Foundation

struct ContextCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "context",
        abstract: "Read authorized cross-Agent handoff context",
        subcommands: [ContextReadCommand.self]
    )
}

struct ContextReadCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "read",
        abstract: "Read omitted items from an authorized cross-Agent handoff snapshot",
        discussion: """
        Returns bounded items from the Host's private handoff snapshot authorized for the calling Agent.
        Authority comes from the calling Agent's verified process tree; --pane, --room/--session, and --window overrides are rejected.
        """
    )

    @Option(name: .long, help: "Handoff UUID supplied in the handoff prompt") var handoff: String
    @Option(name: .long, help: "Specific historical item ID to read") var item: String?
    @Option(name: .long, help: "Return items with sequence greater than this number") var after: Int?
    @Option(name: .long, help: "Character offset inside --item, or item offset when listing") var offset: Int?
    @Option(name: .long, help: "Maximum items to return when listing (1-50)") var limit: Int?
    @Option(name: .long, help: "Maximum text characters to return (256-32768)") var maxChars: Int?
    @OptionGroup var options: GlobalOptions

    func parameters() throws -> [String: JSONValue] {
        try rejectRemoteHost(options, command: "context read")
        guard options.pane == nil, options.room == nil, options.window == nil else {
            throw ValidationError("Handoff context authority comes from the calling Agent; target overrides are not supported.")
        }
        guard let handoffID = UUID(uuidString: handoff) else {
            throw ValidationError("--handoff must be the UUID supplied in the handoff prompt.")
        }

        var params: [String: JSONValue] = [
            "handoffId": .string(handoffID.uuidString.lowercased()),
        ]

        if let item {
            guard
                !item.isEmpty, item.utf8.count <= 256,
                !item.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
                throw ValidationError("--item must be a valid non-empty item identifier.")
            }
            guard after == nil, limit == nil else {
                throw ValidationError("--item cannot be combined with --after or --limit.")
            }
            params["itemId"] = .string(item)
        }
        if let after {
            guard after >= 0 else {
                throw ValidationError("--after must be a non-negative integer.")
            }
            params["afterSequence"] = .int(after)
        }
        if let offset {
            guard offset >= 0 else {
                throw ValidationError("--offset must be a non-negative integer.")
            }
            params["offset"] = .int(offset)
        }
        if let limit {
            guard (1...50).contains(limit) else {
                throw ValidationError("--limit must be between 1 and 50.")
            }
            params["limit"] = .int(limit)
        }
        if let maxChars {
            guard (256...32_768).contains(maxChars) else {
                throw ValidationError("--max-chars must be between 256 and 32768.")
            }
            params["maxChars"] = .int(maxChars)
        }
        return params
    }

    func run() throws {
        let response = try executeRequest(
            method: "handoff.read",
            params: parameters(),
            options: options,
            timeoutSeconds: 30,
            responseLimit: 128 * 1_024
        )
        printResponse(response, json: options.json)
    }
}
