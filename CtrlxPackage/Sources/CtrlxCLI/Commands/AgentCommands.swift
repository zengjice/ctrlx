import ArgumentParser
import Foundation

struct AgentCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "agent", abstract: "Inspect this authenticated Agent and fork/handoff its verified conversation", subcommands: [AgentCurrentCommand.self, AgentReceiptCommand.self, AgentForkCommand.self])
}

func validateAgentScope(_ options: GlobalOptions) throws {
    guard options.pane == nil, options.room == nil, options.window == nil else { throw ValidationError("Agent authority comes from the calling process; target overrides are not supported.") }
}

struct AgentCurrentCommand: LocalRPCCommand {
    static let configuration = CommandConfiguration(commandName: "current", abstract: "Show this process's verified Agent identity")
    @OptionGroup var options: GlobalOptions
    var method: String {
        "agent.current"
    }

    func parameters() throws -> [String: JSONValue] {
        try validateAgentScope(options)
        return [:]
    }
}

struct AgentReceiptCommand: LocalRPCCommand {
    static let configuration = CommandConfiguration(commandName: "receipt", abstract: "Read a tracked message receipt belonging to this conversation")
    @Argument var messageID: String
    @OptionGroup var options: GlobalOptions
    var method: String {
        "agent.receipt"
    }

    func parameters() throws -> [String: JSONValue] {
        try validateAgentScope(options)
        guard let id = UUID(uuidString: messageID) else { throw ValidationError("Expected a tracked message UUID.") }
        return ["message_id": .string(id.uuidString)]
    }
}

struct AgentForkCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "fork", abstract: "Native fork or portable context handoff from this Agent", subcommands: [AgentForkPrepareCommand.self, AgentForkStartCommand.self])
}

struct AgentForkPrepareCommand: LocalRPCCommand {
    static let configuration = CommandConfiguration(commandName: "prepare", abstract: "Read source, Provider, worktree and context-preview options before forking")
    @OptionGroup var options: GlobalOptions
    var method: String {
        "agent.fork.prepare"
    }

    var timeout: TimeInterval {
        180
    }

    func parameters() throws -> [String: JSONValue] {
        try validateAgentScope(options)
        return [:]
    }
}

struct AgentForkStartCommand: LocalRPCCommand {
    static let configuration = CommandConfiguration(commandName: "start", abstract: "Create a new native fork or handoff; reuse --request-id after a timeout", discussion: "Run prepare first. --target-agent selects a cross-Agent handoff; --context uses portable history even for the same Agent. The original Agent keeps running. Current native model/effort are inherited for native forks unless --default-configuration or --provider is supplied.")
    @Option(help: "Stable retry UUID, generated once for this operation") var requestID: String
    @Option(help: "Verified source sessionID from agent current/fork prepare") var conversation: String
    @Option(help: "New window name") var name: String?
    @Option(help: "Target plugin ID; omitted keeps the source Agent type") var targetAgent: String?
    @Flag(help: "Use portable context for a same-Agent fork") var context = false
    @Option(help: "Target Provider ID from prepare") var provider: String?
    @Flag(help: "Use native CLI defaults instead of inheriting source settings") var defaultConfiguration = false
    @Option(help: "Existing directory on this Host") var directory: String?
    @Option(help: "New worktree name") var worktree: String?
    @Option(help: "HEAD from prepare; required with --worktree") var expectedHead: String?
    @Flag(help: "Confirm uncommitted/untracked files will not be copied to the worktree") var allowUncommitted = false
    @Option(help: "Continuation prompt for context handoff") var prompt: String?
    @Option(name: .customLong("pin"), help: "Preview item ID to pin; repeat for more items") var pins: [String] = []
    @Option(help: "Handoff UUID from prepare to return to") var returnTo: String?
    @OptionGroup var options: GlobalOptions
    var method: String {
        "agent.fork"
    }

    var timeout: TimeInterval {
        180
    }

    func parameters() throws -> [String: JSONValue] {
        try validateAgentScope(options)
        guard
            let id = UUID(uuidString: requestID), !conversation.isEmpty,
            (worktree == nil) == (expectedHead == nil), worktree == nil || directory == nil,
            !allowUncommitted || worktree != nil,
            returnTo == nil || UUID(uuidString: returnTo ?? "") != nil, pins.count <= 256,
            prompt == nil || prompt?.utf8.count ?? 0 <= 16 * 1_024 else { throw ValidationError("Use a stable request UUID and verified conversation. Worktree requires --expected-head and excludes --directory. Confirm only actual worktree creation.") }
        var p: [String: JSONValue] = ["request_id": .string(id.uuidString), "conversation_id": .string(conversation)]
        for (key, value) in [("name", name), ("target_agent", targetAgent), ("provider", provider), ("directory", directory.map(localCLIPath)), ("worktree", worktree), ("expected_head", expectedHead), ("prompt", prompt), ("return_to", returnTo)] {
            if let value {
                guard !value.isEmpty else { throw ValidationError("\(key) must not be empty.") }
                p[key] = .string(value)
            }
        }
        p["context"] = .bool(context)
        if defaultConfiguration || provider != nil || context || returnTo != nil {
            p["inherit_configuration"] = .bool(false)
        } else if targetAgent == nil {
            p["inherit_configuration"] = .bool(true)
        }
        if allowUncommitted {
            p["allow_uncommitted"] = .bool(true)
        }
        if !pins.isEmpty {
            p["pinned_items"] = .array(pins.map(JSONValue.string))
        }
        return p
    }
}
