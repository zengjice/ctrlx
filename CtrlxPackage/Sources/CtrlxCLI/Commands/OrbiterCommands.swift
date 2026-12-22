import ArgumentParser
import Foundation

struct OrbiterCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "orbiter",
        abstract: "Operator management for Orbiters and the main Orbie assistant (Tier 0 read, Tier 3A write)",
        subcommands: [
            OrbiterListCommand.self,
            OrbiterDirectoryCommand.self,
            OrbiterShowCommand.self,
            OrbiterSettingsCommand.self,
            OrbiterHistoryCommand.self,
            OrbiterDraftCommand.self,
            OrbiterPrepareCommand.self,
            OrbiterSaveCommand.self,
            OrbiterEnableCommand.self,
            OrbiterDisableCommand.self,
            OrbiterDeleteCommand.self,
            OrbiterRunNowCommand.self,
            OrbiterClearBaselineCommand.self,
            OrbiterSendCommand.self,
            OrbiterRestoreCommand.self,
            OrbiterOpenCommand.self,
            OrbiterDismissSuggestionCommand.self,
            OrbiterMainCommand.self,
        ]
    )
}

struct OrbiterListCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "list", abstract: "List Orbiters on the target Host")
    @Option(name: .long, help: "Pagination offset") var offset = 0
    @OptionGroup var options: GlobalOptions

    func run() throws {
        guard offset >= 0 else { throw ValidationError("--offset must be nonnegative.") }
        let response = try executeRequest(method: "orbiter.list", params: ["offset": .int(offset)], options: options, timeoutSeconds: 30)
        printResponse(response, json: options.json, method: "orbiter.list")
    }
}

struct OrbiterDirectoryCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "directory", abstract: "Read the Orbiter directory page")
    @Option(name: .long, help: "Pagination offset") var offset = 0
    @OptionGroup var options: GlobalOptions

    func run() throws {
        guard offset >= 0 else { throw ValidationError("--offset must be nonnegative.") }
        let response = try executeRequest(method: "orbiter.directory", params: ["offset": .int(offset)], options: options, timeoutSeconds: 30)
        printResponse(response, json: options.json, method: "orbiter.directory")
    }
}

struct OrbiterShowCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "show", abstract: "Inspect one Orbiter's settings and state")
    @Argument(help: "Orbiter conversation ID (e.g. bot/<UUID>)") var id: String
    @OptionGroup var options: GlobalOptions

    func run() throws {
        let response = try executeRequest(method: "orbiter.show", params: ["id": .string(id)], options: options, timeoutSeconds: 30)
        printResponse(response, json: options.json, method: "orbiter.show")
    }
}

struct OrbiterSettingsCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "settings", abstract: "Read an Orbiter's configuration")
    @Argument(help: "Optional Orbiter conversation ID (auto-resolved when exactly one active Orbiter exists)") var id: String?
    @OptionGroup var options: GlobalOptions

    func parameters() -> [String: JSONValue] {
        var params: [String: JSONValue] = [:]
        if let id, !id.isEmpty {
            params["id"] = .string(id)
        }
        return params
    }

    func run() throws {
        let response = try executeRequest(method: "orbiter.settings", params: parameters(), options: options, timeoutSeconds: 30)
        printResponse(response, json: options.json, method: "orbiter.show")
    }
}

struct OrbiterHistoryCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "history", abstract: "Read paginated message history for an Orbiter")
    @Argument(help: "Orbiter conversation ID") var id: String
    @Option(name: .long, help: "Maximum number of recent messages to return (>= 1)") var limit: Int?
    @Option(name: .customLong("ending-at"), help: "Message UUID cursor to read older messages before") var endingAt: String?
    @OptionGroup var options: GlobalOptions

    func parameters() throws -> [String: JSONValue] {
        var params: [String: JSONValue] = ["id": .string(id)]
        if let limit {
            guard limit >= 1 else { throw ValidationError("--limit must be >= 1.") }
            params["limit"] = .int(limit)
        }
        if let endingAt {
            guard UUID(uuidString: endingAt) != nil else { throw ValidationError("--ending-at must be a UUID.") }
            params["ending_at"] = .string(endingAt)
        }
        return params
    }

    func run() throws {
        let response = try executeRequest(method: "orbiter.history", params: parameters(), options: options, timeoutSeconds: 30, responseLimit: 1_024 * 1_024)
        printResponse(response, json: options.json)
    }
}

struct OrbiterDraftCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "draft", abstract: "Read an Orbiter draft generated for a message")
    @Argument(help: "Orbiter conversation ID") var id: String
    @Option(name: .customLong("message-id"), help: "Optional draft message UUID (auto-resolved when a unique verified reply exists)") var messageID: String?
    @OptionGroup var options: GlobalOptions

    func parameters() throws -> [String: JSONValue] {
        var params: [String: JSONValue] = ["id": .string(id)]
        if let messageID {
            guard UUID(uuidString: messageID) != nil else { throw ValidationError("--message-id must be a UUID.") }
            params["message_id"] = .string(messageID)
        }
        return params
    }

    func run() throws {
        let response = try executeRequest(
            method: "orbiter.draft",
            params: parameters(),
            options: options,
            timeoutSeconds: 30
        )
        printResponse(response, json: options.json)
    }
}

struct OrbiterPrepareCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "prepare", abstract: "Prepare an Orbiter bot runtime")
    @Argument(help: "Orbiter ID") var id: String
    @Option(name: .long, help: "Expected revision (>= 1)") var revision: Int
    @OptionGroup var options: GlobalOptions

    func run() throws {
        guard revision >= 1 else { throw ValidationError("--revision must be >= 1.") }
        let response = try executeRequest(
            method: "orbiter.prepare",
            params: ["id": .string(id), "revision": .int(revision)],
            options: options,
            timeoutSeconds: 60
        )
        printResponse(response, json: options.json)
    }
}

struct OrbiterSaveCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "save", abstract: "Save an Orbiter bot definition JSON file")
    @Option(name: .long, help: "Local JSON file encoding OrbiterBot (up to 256 KiB)") var file: String
    @OptionGroup var options: GlobalOptions

    func run() throws {
        let path = localCLIPath(file)
        let data = try Data(contentsOf: URL(fileURLWithPath: path))
        guard data.count <= 256 * 1_024 else { throw ValidationError("Orbiter JSON exceeds 256 KiB.") }
        let value = try JSONDecoder().decode(JSONValue.self, from: data)
        let response = try executeRequest(method: "orbiter.save", params: ["bot": value], options: options, timeoutSeconds: 60)
        printResponse(response, json: options.json)
    }
}

struct OrbiterEnableCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "enable", abstract: "Activate an Orbiter bot")
    @Argument(help: "Orbiter ID") var id: String
    @Option(name: .long, help: "Expected revision (>= 1)") var revision: Int
    @OptionGroup var options: GlobalOptions

    func run() throws {
        guard revision >= 1 else { throw ValidationError("--revision must be >= 1.") }
        let response = try executeRequest(
            method: "orbiter.set_state",
            params: ["id": .string(id), "revision": .int(revision), "state": .string("active")],
            options: options,
            timeoutSeconds: 30
        )
        printResponse(response, json: options.json)
    }
}

struct OrbiterDisableCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "disable", abstract: "Disable an Orbiter bot")
    @Argument(help: "Orbiter ID") var id: String
    @Option(name: .long, help: "Expected revision (>= 1)") var revision: Int
    @OptionGroup var options: GlobalOptions

    func run() throws {
        guard revision >= 1 else { throw ValidationError("--revision must be >= 1.") }
        let response = try executeRequest(
            method: "orbiter.set_state",
            params: ["id": .string(id), "revision": .int(revision), "state": .string("disabled")],
            options: options,
            timeoutSeconds: 30
        )
        printResponse(response, json: options.json)
    }
}

struct OrbiterDeleteCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "delete", abstract: "Delete an Orbiter bot")
    @Argument(help: "Orbiter ID") var id: String
    @Option(name: .long, help: "Expected revision (>= 1)") var revision: Int
    @OptionGroup var options: GlobalOptions

    func run() throws {
        guard revision >= 1 else { throw ValidationError("--revision must be >= 1.") }
        let response = try executeRequest(
            method: "orbiter.set_state",
            params: ["id": .string(id), "revision": .int(revision), "state": .string("deleted")],
            options: options,
            timeoutSeconds: 30
        )
        printResponse(response, json: options.json)
    }
}

struct OrbiterRunNowCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "run-now", abstract: "Trigger an immediate run of an Orbiter bot")
    @Argument(help: "Orbiter ID") var id: String
    @Option(name: .long, help: "Expected revision (>= 1)") var revision: Int
    @Option(name: .customLong("message-id"), help: "Optional idempotency message UUID") var messageID: String?
    @OptionGroup var options: GlobalOptions

    func run() throws {
        guard revision >= 1 else { throw ValidationError("--revision must be >= 1.") }
        var params: [String: JSONValue] = ["id": .string(id), "revision": .int(revision)]
        if let messageID {
            guard UUID(uuidString: messageID) != nil else { throw ValidationError("--message-id must be a UUID.") }
            params["message_id"] = .string(messageID)
        }
        let response = try executeRequest(method: "orbiter.run_now", params: params, options: options, timeoutSeconds: 60)
        printResponse(response, json: options.json)
    }
}

struct OrbiterClearBaselineCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "clear-baseline", abstract: "Clear an Orbiter bot's baseline message")
    @Argument(help: "Orbiter ID") var id: String
    @Option(name: .long, help: "Expected revision (>= 1)") var revision: Int
    @Option(name: .customLong("expected-baseline"), help: "Expected baseline message UUID") var expectedBaseline: String
    @OptionGroup var options: GlobalOptions

    func run() throws {
        guard revision >= 1 else { throw ValidationError("--revision must be >= 1.") }
        guard UUID(uuidString: expectedBaseline) != nil else { throw ValidationError("--expected-baseline must be a UUID.") }
        let response = try executeRequest(
            method: "orbiter.clear_baseline",
            params: [
                "id": .string(id),
                "revision": .int(revision),
                "expected_baseline_message_id": .string(expectedBaseline),
            ],
            options: options,
            timeoutSeconds: 30
        )
        printResponse(response, json: options.json)
    }
}

struct OrbiterSendCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "send", abstract: "Send a message to an Orbiter or Orbie conversation")
    @Argument(help: "Orbiter conversation ID") var id: String
    @Argument(help: "Message text (or pass --text)") var positionalText: String?
    @Option(name: .long, help: "Message text") var text: String?
    @Option(name: .customLong("message-id"), help: "Optional idempotency message UUID") var messageID: String?
    @Option(name: .customLong("expected-conversation"), help: "Optional expected Agent conversation ID") var expectedConversation: String?
    @Option(name: .customLong("expected-runtime"), help: "Optional expected Agent runtime ID") var expectedRuntime: String?
    @Option(name: .long, help: "Optional expected bot revision") var revision: Int?
    @OptionGroup var options: GlobalOptions

    func parameters() throws -> [String: JSONValue] {
        guard (positionalText != nil) != (text != nil) else {
            throw ValidationError("Specify message text either positionally or with --text.")
        }
        let body = (text ?? positionalText ?? "")
        guard !body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw ValidationError("Message text cannot be empty.")
        }
        var params: [String: JSONValue] = ["id": .string(id), "text": .string(body)]
        if let messageID {
            guard UUID(uuidString: messageID) != nil else { throw ValidationError("--message-id must be a UUID.") }
            params["message_id"] = .string(messageID)
        }
        if let expectedConversation, !expectedConversation.isEmpty {
            params["expected_conversation_id"] = .string(expectedConversation)
        }
        if let expectedRuntime, !expectedRuntime.isEmpty {
            params["expected_runtime_id"] = .string(expectedRuntime)
        }
        if let revision {
            guard revision >= 1 else { throw ValidationError("--revision must be >= 1.") }
            params["revision"] = .int(revision)
        }
        return params
    }

    func run() throws {
        let response = try executeRequest(method: "orbiter.send", params: parameters(), options: options, timeoutSeconds: 60)
        printResponse(response, json: options.json)
    }
}

struct OrbiterRestoreCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "restore", abstract: "Restore an Orbiter's backing Agent conversation")
    @Argument(help: "Orbiter ID") var id: String
    @OptionGroup var options: GlobalOptions

    func run() throws {
        let response = try executeRequest(method: "orbiter.restore", params: ["id": .string(id)], options: options, timeoutSeconds: 60)
        printResponse(response, json: options.json)
    }
}

struct OrbiterOpenCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "open", abstract: "Open an Orbiter conversation snapshot")
    @Argument(help: "Orbiter ID") var id: String
    @OptionGroup var options: GlobalOptions

    func run() throws {
        let response = try executeRequest(method: "orbiter.open", params: ["id": .string(id)], options: options, timeoutSeconds: 30)
        printResponse(response, json: options.json)
    }
}

struct OrbiterDismissSuggestionCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "dismiss-suggestion", abstract: "Dismiss a suggested Orbiter draft")
    @Argument(help: "Suggestion message UUID") var messageID: String
    @OptionGroup var options: GlobalOptions

    func run() throws {
        guard UUID(uuidString: messageID) != nil else { throw ValidationError("Expected a message UUID.") }
        let response = try executeRequest(
            method: "orbiter.dismiss_suggestion",
            params: ["message_id": .string(messageID)],
            options: options,
            timeoutSeconds: 30
        )
        printResponse(response, json: options.json)
    }
}

struct OrbiterMainCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "main",
        abstract: "Inspect and manage the Host's main Orbie assistant",
        subcommands: [
            OrbiterMainStatusCommand.self,
            OrbiterMainEnableCommand.self,
            OrbiterMainDisableCommand.self,
            OrbiterMainCreateCommand.self,
            OrbiterMainResetCommand.self,
            OrbiterMainClearUnstartedCommand.self,
        ]
    )
}

struct OrbiterMainStatusCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "status", abstract: "Read main Orbie status and snapshot")
    @OptionGroup var options: GlobalOptions

    func run() throws {
        let response = try executeRequest(method: "orbiter.main.status", options: options, timeoutSeconds: 30)
        printResponse(response, json: options.json)
    }
}

struct OrbiterMainEnableCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "enable", abstract: "Enable the main Orbie assistant")
    @OptionGroup var options: GlobalOptions

    func run() throws {
        let response = try executeRequest(method: "orbiter.main.set_enabled", params: ["enabled": .bool(true)], options: options, timeoutSeconds: 30)
        printResponse(response, json: options.json)
    }
}

struct OrbiterMainDisableCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "disable", abstract: "Disable the main Orbie assistant")
    @OptionGroup var options: GlobalOptions

    func run() throws {
        let response = try executeRequest(method: "orbiter.main.set_enabled", params: ["enabled": .bool(false)], options: options, timeoutSeconds: 30)
        printResponse(response, json: options.json)
    }
}

struct OrbiterMainCreateCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "create", abstract: "Create the main Orbie assistant using a plugin")
    @Option(name: .long, help: "Agent plugin ID (e.g. codex or claude-code)") var plugin: String
    @Option(name: .long, help: "Optional Provider ID") var provider: String?
    @OptionGroup var options: GlobalOptions

    func run() throws {
        var params: [String: JSONValue] = ["plugin_id": .string(plugin)]
        if let provider, !provider.isEmpty {
            params["provider_id"] = .string(provider)
        }
        let response = try executeRequest(method: "orbiter.main.create", params: params, options: options, timeoutSeconds: 60)
        printResponse(response, json: options.json)
    }
}

struct OrbiterMainResetCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "reset", abstract: "Reset the main Orbie assistant")
    @OptionGroup var options: GlobalOptions

    func run() throws {
        let response = try executeRequest(method: "orbiter.main.reset", options: options, timeoutSeconds: 60)
        printResponse(response, json: options.json)
    }
}

struct OrbiterMainClearUnstartedCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "clear-unstarted", abstract: "Clear an unstarted main Orbie draft")
    @OptionGroup var options: GlobalOptions

    func run() throws {
        let response = try executeRequest(method: "orbiter.main.clear_unstarted", options: options, timeoutSeconds: 30)
        printResponse(response, json: options.json)
    }
}
