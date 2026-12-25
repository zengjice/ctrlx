import ArgumentParser
import Darwin
import Foundation

struct OrbieCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "orbie", abstract: "Manage Agents, Workflows and vocabulary from the verified Orbie conversation", subcommands: [OrbieTabsCommand.self, OrbieAgentsCommand.self, OrbieWorkflowsCommand.self, OrbieEnginesCommand.self, OrbieVocabularyCommand.self])
}

struct OrbieAgentsCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "agents", subcommands: [OrbieAgentsDelegateCommand.self, OrbieAgentsPendingCommand.self, OrbieAgentsListCommand.self, OrbieAgentsShowCommand.self, OrbieAgentsDiscoverCommand.self, OrbieAgentsCreateCommand.self, OrbieAgentsForkCommand.self, OrbieAgentsAssociateCommand.self, OrbieAgentsSendCommand.self, OrbieAgentsReceiptCommand.self, OrbieAgentsHistoryCommand.self, OrbieAgentsRestoreCommand.self, OrbieAgentsOpenCommand.self, OrbieAgentsStopWaitingCommand.self])
}

struct OrbieWorkflowsCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "workflows", subcommands: [OrbieWorkflowsTemplatesCommand.self, OrbieWorkflowsTemplateCommand.self, OrbieWorkflowsListCommand.self, OrbieWorkflowsShowCommand.self, OrbieWorkflowsRunsCommand.self, OrbieWorkflowsRunCommand.self, OrbieWorkflowsInvocationsCommand.self, OrbieWorkflowsTextCommand.self, OrbieWorkflowsBackgroundResultCommand.self, OrbieWorkflowsStartCommand.self, OrbieWorkflowsPauseCommand.self, OrbieWorkflowsResumeCommand.self, OrbieWorkflowsEndCommand.self, OrbieWorkflowsValidateCommand.self, OrbieWorkflowsSaveCommand.self])
}

struct OrbieVocabularyCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "vocabulary", abstract: "Collect personal words through the built-in Vocabulary Orbiter", subcommands: [OrbieVocabularyPresetCommand.self, OrbieVocabularyCollectCommand.self, OrbieVocabularyApplyResultCommand.self, OrbieVocabularyShowCommand.self, OrbieVocabularySnapshotCommand.self])
}

struct OrbieVocabularyPresetCommand: OrbieRPCCommand {
    static let configuration = CommandConfiguration(commandName: "preset", abstract: "Inspect the built-in Vocabulary Orbiter and its input contract")
    @OptionGroup var options: GlobalOptions
    var method: String {
        "orbie.vocabulary.preset"
    }

    func parameters() throws -> [String: JSONValue] {
        [:]
    }
}

struct OrbieVocabularyCollectCommand: OrbieRPCCommand {
    static let configuration = CommandConfiguration(commandName: "collect", abstract: "Run one batch with the enabled Vocabulary assistant. Reuse both UUIDs to retry.")
    @Option(transform: parseOrbieUUID) var requestID: UUID
    @Option(transform: parseOrbieUUID) var messageID: UUID
    @Option var pluginID: String
    @Option var providerID: String?
    @Option(help: "Explicit terms, confirmed aliases and source JSON, at most 32 KB") var file: String
    @OptionGroup var options: GlobalOptions
    var method: String {
        "orbie.vocabulary.collect"
    }

    func parameters() throws -> [String: JSONValue] {
        guard !pluginID.isEmpty, providerID == nil || providerID?.isEmpty == false else { throw ValidationError("Choose an engine and optional Provider from orbie engines.") }
        var result: [String: JSONValue] = try ["requestID": .string(requestID.uuidString), "messageID": .string(messageID.uuidString), "pluginID": .string(pluginID), "input": readVocabularyJSON(file)]
        if let providerID {
            result["providerID"] = .string(providerID)
        }
        return result
    }
}

struct OrbieVocabularyApplyResultCommand: OrbieRPCCommand {
    static let configuration = CommandConfiguration(commandName: "apply-result", abstract: "Validate a preset Orbiter's verified result and update the vocabulary")
    @Argument var id: String
    @Option(transform: parseOrbieUUID) var messageID: UUID
    @OptionGroup var options: GlobalOptions
    var method: String {
        "orbie.vocabulary.applyResult"
    }

    func parameters() throws -> [String: JSONValue] {
        guard validOrbieAgentID(id) else { throw ValidationError("Use the ID returned by vocabulary collect.") }
        return ["id": .string(id), "messageID": .string(messageID.uuidString)]
    }
}

private func readVocabularyJSON(_ file: String) throws -> JSONValue {
    let handle = try FileHandle(forReadingFrom: URL(fileURLWithPath: file))
    defer { try? handle.close() }
    let data = try handle.read(upToCount: 32_001) ?? Data()
    guard data.count <= 32_000 else { throw ValidationError("Vocabulary input exceeds 32 KB.") }
    return try JSONDecoder().decode(JSONValue.self, from: data)
}

struct OrbieVocabularyShowCommand: OrbieRPCCommand {
    static let configuration = CommandConfiguration(commandName: "show")
    @OptionGroup var options: GlobalOptions
    var method: String {
        "orbie.vocabulary.show"
    }

    func parameters() throws -> [String: JSONValue] {
        [:]
    }
}

struct OrbieVocabularySnapshotCommand: OrbieRPCCommand {
    static let configuration = CommandConfiguration(commandName: "snapshot", abstract: "Inspect the bounded vocabulary used at the next recording start")
    @Option var directory: String?
    @OptionGroup var options: GlobalOptions
    var method: String {
        "orbie.vocabulary.snapshot"
    }

    func parameters() throws -> [String: JSONValue] {
        if let directory {
            guard directory.hasPrefix("/"), directory.utf8.count <= 4_096, !directory.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else { throw ValidationError("Use an absolute project directory.") }
            return ["directory": .string(directory)]
        }
        return [:]
    }
}

struct OrbieQueryOptions: ParsableArguments {
    @Option var query: String?
    @Option var limit = 8
    @Option var offset = 0
    @Option var since: String?
    @OptionGroup var options: GlobalOptions
    func parameters() throws -> [String: JSONValue] {
        try validateOrbieTargets(options)
        guard (query?.utf8.count ?? 0) <= 256, (1...12).contains(limit), (0...100_000).contains(offset), since == nil || ISO8601DateFormatter().date(from: since ?? "") != nil else {
            throw ValidationError("Use query up to 256 UTF-8 bytes, limit 1–12, and an ISO-8601 --since timestamp.")
        }
        var params: [String: JSONValue] = ["query": .string(query ?? ""), "limit": .int(limit), "offset": .int(offset)]
        if let since {
            params["since"] = .string(since)
        }
        return params
    }
}

struct OrbieTabsCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "tabs", abstract: "Inspect local Agent tabs without associating or moving them", subcommands: [OrbieTabsListCommand.self, OrbieTabsContentCommand.self])
}

struct OrbieTabsListCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "list", abstract: "List Agent tabs, optionally filtered by exact Room name")
    @Option var limit = 12
    @Option var offset = 0
    @OptionGroup var options: GlobalOptions

    func parameters() throws -> [String: JSONValue] {
        guard options.pane == nil, options.window == nil, options.room?.isEmpty != true, (1...50).contains(limit), (0...100_000).contains(offset) else {
            throw ValidationError("Use an optional --room name, limit 1–50 and nonnegative offset.")
        }
        var p: [String: JSONValue] = ["limit": .int(limit), "offset": .int(offset)]
        if let room = options.room {
            p["room"] = .string(room)
        }
        return p
    }

    func run() throws {
        try printResponse(executeRequest(method: "orbie.tabs.list", params: parameters(), options: options, timeoutSeconds: 30, responseLimit: 1_024 * 1_024), json: true)
    }
}

struct OrbieTabsContentCommand: OrbieRPCCommand {
    static let configuration = CommandConfiguration(commandName: "content", abstract: "Read recent user messages and replies from a listed tab, newest page first")
    @Argument(help: "HOST_UUID/PANE_UUID from tabs list") var id: String
    @Option(name: .customLong("conversation-id")) var conversationID: String
    @Option(name: .customLong("runtime-id")) var runtimeID: String
    @Option(help: "Read strictly before the returned olderPageBeforeID", transform: parseOrbieUUID) var before: UUID?
    @Option var limit = 6
    @OptionGroup var options: GlobalOptions
    var method: String {
        "orbie.tabs.content"
    }

    func parameters() throws -> [String: JSONValue] {
        guard validOrbieAgentID(id), !id.hasPrefix("creation/"), !conversationID.isEmpty, !runtimeID.isEmpty, (1...12).contains(limit) else {
            throw ValidationError("Use the current tab ID, conversation and runtime from tabs list and a limit of 1–12.")
        }
        var p: [String: JSONValue] = ["id": .string(id), "conversationID": .string(conversationID), "runtimeID": .string(runtimeID), "limit": .int(limit)]
        if let before {
            p["before"] = .string(before.uuidString)
        }
        return p
    }
}

struct OrbieAgentsPendingCommand: OrbieRPCCommand {
    static let configuration = CommandConfiguration(commandName: "pending", abstract: "List unfinished Orbie delegations and their receipt IDs, newest request first")
    @Option var limit = 8
    @Option var offset = 0
    @OptionGroup var options: GlobalOptions
    var method: String {
        "orbie.agents.pending"
    }

    func parameters() throws -> [String: JSONValue] {
        guard (1...12).contains(limit), (0...100_000).contains(offset) else {
            throw ValidationError("Use limit 1–12 and a nonnegative offset.")
        }
        return ["limit": .int(limit), "offset": .int(offset)]
    }
}

struct OrbieAgentsDelegateCommand: OrbieRPCCommand {
    static let configuration = CommandConfiguration(commandName: "delegate", abstract: "Delegate once to an existing project Agent or Orbiter in place, or start a one-off Agent with a title and plugin.")
    @Option(name: .customLong("parent-message-id"), transform: parseOrbieUUID) var parentMessageID: UUID
    @Option(name: .customLong("request-id"), transform: parseOrbieUUID) var requestID: UUID
    @Option(help: "HOST_UUID/PANE_UUID for an Agent or bot/UUID for a saved Orbiter. Project Agents stay in their Room.") var id: String?
    @Option(name: .customLong("source-message-id"), help: "Optional saved Orbiter message from agents history. Native tab rows are not delivery receipts.", transform: parseOrbieUUID) var sourceMessageID: UUID?
    @Option(name: .customLong("conversation-id")) var conversationID: String?
    @Option(name: .customLong("runtime-id")) var runtimeID: String?
    @Option var title: String?
    @Option(name: .customLong("plugin-id")) var pluginID: String?
    @Option(name: .customLong("provider-id")) var providerID: String?
    @Option(name: .long, help: "Optional model ID for a newly launched ordinary Agent (from orbie engines --models)") var model: String?
    @Option(name: .long, help: "Optional reasoning effort level for --model") var effort: String?
    @Option var directory: String
    @Option var text: String
    @Flag var notify = false
    @Flag(inversion: .prefixedNo, help: "Ask Orbie to check the returned evidence and summarize it when the request is still current.") var summarize = true
    @OptionGroup var options: GlobalOptions
    var method: String {
        "orbie.agents.delegate"
    }

    func parameters() throws -> [String: JSONValue] {
        guard directory.hasPrefix("/"), !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, text.utf8.count <= 32_000 else {
            throw ValidationError("Supply an absolute directory and nonempty brief up to 32 KB.")
        }
        if effort != nil, model == nil || model?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == true {
            throw ValidationError("Specify --model alongside --effort.")
        }
        var p: [String: JSONValue] = [
            "parentMessageID": .string(parentMessageID.uuidString), "requestID": .string(requestID.uuidString),
            "text": .string(text), "directory": .string(directory), "notify": .bool(notify), "summarize": .bool(summarize),
        ]
        if let id, validOrbieAgentID(id), id.hasPrefix("bot/"), conversationID == nil, runtimeID == nil, title == nil, pluginID == nil, providerID == nil, model == nil, effort == nil, sourceMessageID == nil {
            p["id"] = .string(id)
        } else if let id, validOrbieAgentID(id), !id.hasPrefix("creation/"), let conversationID, !conversationID.isEmpty, let runtimeID, !runtimeID.isEmpty, title == nil, pluginID == nil, providerID == nil, model == nil, effort == nil {
            p["id"] = .string(id)
            p["conversationID"] = .string(conversationID)
            p["runtimeID"] = .string(runtimeID)
            if let sourceMessageID {
                p["sourceMessageID"] = .string(sourceMessageID.uuidString)
            }
        } else if let title, let pluginID, id == nil, conversationID == nil, runtimeID == nil, sourceMessageID == nil {
            p["title"] = .string(title)
            p["pluginID"] = .string(pluginID)
            if let providerID {
                p["providerID"] = .string(providerID)
            }
            if let model {
                let trimmed = model.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { throw ValidationError("Use a nonempty --model ID.") }
                p["model"] = .string(trimmed)
            }
            if let effort {
                let trimmed = effort.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { throw ValidationError("Use a nonempty --effort level.") }
                p["effort"] = .string(trimmed)
            }
        } else {
            throw ValidationError("Use --id with --conversation-id and --runtime-id, or --title with --plugin-id (and optional --provider-id/--model/--effort).")
        }
        return p
    }
}

struct OrbieAgentsListCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "list")
    @OptionGroup var queryOptions: OrbieQueryOptions
    func parameters() throws -> [String: JSONValue] {
        try queryOptions.parameters()
    }

    func run() throws {
        try printResponse(executeRequest(method: "orbie.agents.list", params: parameters(), options: queryOptions.options, timeoutSeconds: 30, responseLimit: 1_024 * 1_024), json: true)
    }
}

struct OrbieWorkflowsTemplatesCommand: OrbieRPCCommand {
    static let configuration = CommandConfiguration(commandName: "templates", abstract: "List scenario goals, roles, effects and expected evidence")
    @OptionGroup var options: GlobalOptions
    var method: String {
        "orbie.workflows.templates"
    }

    func parameters() throws -> [String: JSONValue] {
        [:]
    }
}

struct OrbieWorkflowsTemplateCommand: OrbieRPCCommand {
    static let configuration = CommandConfiguration(commandName: "template", abstract: "Preview an unbound definition without saving or starting it")
    @Argument(help: "Scenario ID from workflows templates") var scenario: String
    @Flag(help: "Include a local commit after review for development scenarios") var commit = false
    @Flag(help: "Include human approval, publication and verification for Release") var publish = false
    @Flag(name: .customLong("no-artifacts"), help: "Skip local Git HEAD and artifact SHA-256 verification for Release publication while keeping human approval") var noArtifacts = false
    @Option(name: .customLong("output"), help: "Write the unwrapped definition JSON directly to a file for validate/save") var output: String?
    @OptionGroup var options: GlobalOptions
    var method: String {
        "orbie.workflows.template"
    }

    func parameters() throws -> [String: JSONValue] {
        guard !scenario.isEmpty, !(commit && publish) else { throw ValidationError("Choose a scenario and at most one optional action.") }
        guard !noArtifacts || publish else { throw ValidationError("Use --no-artifacts only with --publish.") }
        var p: [String: JSONValue] = ["scenario": .string(scenario), "commit": .bool(commit), "publish": .bool(publish)]
        if noArtifacts {
            p["requiresArtifacts"] = .bool(false)
        }
        return p
    }

    static func writeDefinition(from response: JSONRPCResponse, to path: String) throws -> String {
        guard let definition = response.result?["definition"] else {
            throw ValidationError("The Host response did not include a workflow definition.")
        }
        let resolved = localCLIPath(path)
        let url = URL(fileURLWithPath: resolved)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(definition).write(to: url, options: .atomic)
        return resolved
    }

    func run() throws {
        try validateOrbieTargets(options)
        let response = try executeRequest(method: method, params: parameters(), options: options, timeoutSeconds: 120, responseLimit: 1_024 * 1_024)
        if let output {
            let written = try Self.writeDefinition(from: response, to: output)
            printResponse(.init(id: response.id, result: ["written": .string(written), "scenario": .string(scenario)]), json: true)
        } else {
            printResponse(response, json: true)
        }
    }
}

struct OrbieWorkflowsListCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "list")
    @OptionGroup var queryOptions: OrbieQueryOptions
    @Option var tag: String?
    func run() throws {
        var params = try queryOptions.parameters()
        if let tag {
            params["tag"] = .string(tag)
        }
        try printResponse(executeRequest(method: "orbie.workflows.list", params: params, options: queryOptions.options, timeoutSeconds: 30, responseLimit: 128 * 1_024), json: true)
    }
}

struct OrbieAgentsShowCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "show")
    @Argument(help: "HOST_UUID/PANE_UUID from agents list") var id: String
    @OptionGroup var options: GlobalOptions
    func parameters() throws -> [String: JSONValue] {
        try validateOrbieTargets(options)
        guard validOrbieAgentID(id) else { throw ValidationError("Choose an identity from orbie agents list.") }
        return ["id": .string(id)]
    }

    func run() throws {
        try printResponse(executeRequest(method: "orbie.agents.show", params: parameters(), options: options, timeoutSeconds: 30, responseLimit: 32 * 1_024), json: true)
    }
}

struct OrbieWorkflowsShowCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "show")
    @Argument var id: String
    @OptionGroup var options: GlobalOptions
    func run() throws {
        try validateOrbieTargets(options)
        guard UUID(uuidString: id) != nil else { throw ValidationError("Choose a Workflow UUID from orbie workflows list.") }
        try printResponse(executeRequest(method: "orbie.workflows.show", params: ["id": .string(id)], options: options, timeoutSeconds: 30, responseLimit: 1_024 * 1_024), json: true)
    }
}

private func validateOrbieTargets(_ options: GlobalOptions) throws {
    try rejectRemoteHost(options, command: "orbie")
    guard options.pane == nil, options.room == nil, options.window == nil else { throw ValidationError("Orbie queries authenticate the calling Agent. Target overrides are not supported.") }
}

private func validOrbieAgentID(_ id: String) -> Bool {
    let parts = id.split(separator: "/")
    return parts.count == 2 && UUID(uuidString: String(parts[1])) != nil && (parts[0] == "bot" || parts[0] == "creation" || UUID(uuidString: String(parts[0])) != nil)
}

protocol OrbieRPCCommand: ParsableCommand {
    var options: GlobalOptions { get }
    var method: String { get }
    func parameters() throws -> [String: JSONValue]
}

extension OrbieRPCCommand {
    func run() throws {
        try validateOrbieTargets(options)
        try printResponse(executeRequest(method: method, params: parameters(), options: options, timeoutSeconds: 120, responseLimit: 1_024 * 1_024), json: true)
    }
}

struct OrbieEnginesCommand: OrbieRPCCommand {
    static let configuration = CommandConfiguration(commandName: "engines", abstract: "List enabled engines, readiness, account quota summaries, Providers, and optional model/effort catalogs on this Host")
    @Flag(name: .long, help: "Probe and return available models and supported effort tiers for each matching engine") var models = false
    @Option(name: .customLong("plugin-id"), help: "Filter to a single engine plugin ID") var pluginID: String?
    @Option(name: .customLong("provider-id"), help: "Inspect a specific Provider ID (requires --plugin-id)") var providerID: String?
    @Flag(name: .long, help: "Bypass the Host model catalog cache (implies --models)") var refresh = false
    @OptionGroup var options: GlobalOptions
    var method: String {
        "orbie.engines"
    }

    func parameters() throws -> [String: JSONValue] {
        try validateOrbieTargets(options)
        if let pluginID, pluginID.isEmpty {
            throw ValidationError("Use a nonempty --plugin-id.")
        }
        if let providerID, providerID.isEmpty || pluginID == nil {
            throw ValidationError("Specify --plugin-id alongside a nonempty --provider-id.")
        }
        var p: [String: JSONValue] = [:]
        if models || refresh {
            p["includeModels"] = .bool(true)
        }
        if refresh {
            p["refresh"] = .bool(true)
        }
        if let pluginID {
            p["pluginID"] = .string(pluginID)
        }
        if let providerID {
            p["providerID"] = .string(providerID)
        }
        return p
    }
}

struct OrbieAgentsDiscoverCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "discover", abstract: "Find local Agents, their current availability and Workflow targets")
    @OptionGroup var queryOptions: OrbieQueryOptions
    func run() throws {
        guard queryOptions.since == nil else { throw ValidationError("Discovery has no message timestamps; use agents list for --since.") }
        try printResponse(executeRequest(method: "orbie.agents.discover", params: queryOptions.parameters(), options: queryOptions.options, timeoutSeconds: 30), json: true)
    }
}

struct OrbieAgentsCreateCommand: OrbieRPCCommand {
    static let configuration = CommandConfiguration(commandName: "create", abstract: "Prepare a legacy Agent draft without registering a saved Bot or sending")
    @Option(transform: parseOrbieUUID) var requestID: UUID
    @Option var title: String
    @Option var directory: String
    @Option var goal: String
    @Option var pluginID: String
    @Option var providerID: String?
    @Option(name: .long, help: "Optional model ID for the launched Agent (from orbie engines --models)") var model: String?
    @Option(name: .long, help: "Optional reasoning effort level for --model") var effort: String?
    @OptionGroup var options: GlobalOptions
    var method: String {
        "orbie.agents.create"
    }

    func parameters() throws -> [String: JSONValue] {
        try validateOrbieTargets(options)
        if effort != nil, model == nil || model?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == true {
            throw ValidationError("Specify --model alongside --effort.")
        }
        var p: [String: JSONValue] = ["requestID": .string(requestID.uuidString), "title": .string(title), "directory": .string(directory), "goal": .string(goal), "pluginID": .string(pluginID)]
        if let providerID {
            p["providerID"] = .string(providerID)
        }
        if let model {
            let trimmed = model.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { throw ValidationError("Use a nonempty --model ID.") }
            p["model"] = .string(trimmed)
        }
        if let effort {
            let trimmed = effort.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { throw ValidationError("Use a nonempty --effort level.") }
            p["effort"] = .string(trimmed)
        }
        return p
    }
}

struct OrbieExpectedAgent: ParsableArguments {
    @Argument var id: String
    @Option var conversationID: String
    @Option var runtimeID: String

    var identity: [String: JSONValue] {
        ["id": .string(id), "conversationID": .string(conversationID), "runtimeID": .string(runtimeID)]
    }

    func parameters(allowsNewConversation: Bool = false) throws -> [String: JSONValue] {
        guard validOrbieAgentID(id), UUID(uuidString: conversationID) != nil || (allowsNewConversation && conversationID.isEmpty), !runtimeID.isEmpty else { throw ValidationError("Use the ID, conversation ID and runtime ID returned by discover or show. A new Agent may have an empty conversation ID.") }
        return identity
    }
}

struct OrbieAgentsForkCommand: OrbieRPCCommand {
    static let configuration = CommandConfiguration(commandName: "fork", abstract: "Fork a verified local conversation in its project, including a working Agent. Sends no task.")
    @OptionGroup var target: OrbieExpectedAgent
    @Option(transform: parseOrbieUUID) var requestID: UUID
    @Option var title: String
    @Option var directory: String
    @OptionGroup var options: GlobalOptions
    var method: String {
        "orbie.agents.fork"
    }

    func parameters() throws -> [String: JSONValue] {
        // The Host checks the native conversation format against the source engine.
        guard validOrbieAgentID(target.id), !target.id.hasPrefix("creation/"), !target.runtimeID.isEmpty, !target.conversationID.isEmpty else {
            throw ValidationError("Choose a live Agent with a verified conversation from discover.")
        }
        var p = target.identity
        p["requestID"] = .string(requestID.uuidString)
        p["title"] = .string(title)
        p["directory"] = .string(directory)
        return p
    }
}

struct OrbieAgentsAssociateCommand: OrbieRPCCommand {
    static let configuration = CommandConfiguration(commandName: "associate")
    @OptionGroup var target: OrbieExpectedAgent
    @OptionGroup var options: GlobalOptions
    var method: String {
        "orbie.agents.associate"
    }

    func parameters() throws -> [String: JSONValue] {
        try target.parameters()
    }
}

struct OrbieAgentsSendCommand: OrbieRPCCommand {
    static let configuration = CommandConfiguration(commandName: "send", abstract: "Send a tracked task; reuse its message ID after a lost response")
    @OptionGroup var target: OrbieExpectedAgent
    @Option(transform: parseOrbieUUID) var messageID: UUID
    @Option var text: String
    @OptionGroup var options: GlobalOptions
    var method: String {
        "orbie.agents.send"
    }

    func parameters() throws -> [String: JSONValue] {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, text.utf8.count <= 32_000 else { throw ValidationError("Use nonblank text up to 32 KB.") }
        return try target.parameters(allowsNewConversation: true).merging(["messageID": .string(messageID.uuidString), "text": .string(text)]) { _, new in new }
    }
}

struct OrbieAgentsHistoryCommand: OrbieRPCCommand {
    static let configuration = CommandConfiguration(commandName: "history")
    @Argument var id: String
    @Option(transform: parseOrbieUUID) var endingAt: UUID?
    @Option var limit = 8
    @OptionGroup var options: GlobalOptions
    var method: String {
        "orbie.agents.history"
    }

    func parameters() throws -> [String: JSONValue] {
        guard validOrbieAgentID(id), (1...12).contains(limit) else { throw ValidationError("Use an Agent ID from list and limit 1–12.") }
        var p: [String: JSONValue] = ["id": .string(id), "limit": .int(limit)]
        if let endingAt {
            p["endingAt"] = .string(endingAt.uuidString)
        }
        return p
    }
}

struct OrbieAgentsReceiptCommand: OrbieRPCCommand {
    static let configuration = CommandConfiguration(commandName: "receipt", abstract: "Read an Orbiter message or a project Agent's tracked delegation receipt.")
    @Argument var id: String
    @Option(transform: parseOrbieUUID) var messageID: UUID
    @OptionGroup var options: GlobalOptions
    var method: String {
        "orbie.agents.receipt"
    }

    func parameters() throws -> [String: JSONValue] {
        guard validOrbieAgentID(id) else { throw ValidationError("Use the Agent ID from the delegation or agents list.") }
        return ["id": .string(id), "messageID": .string(messageID.uuidString)]
    }
}

struct OrbieAgentsStopWaitingCommand: OrbieRPCCommand {
    static let configuration = CommandConfiguration(commandName: "stop-waiting", abstract: "Stop waiting for an Orbiter message or tracked delegation. The Agent keeps running.")
    @Argument var id: String
    @Option(transform: parseOrbieUUID) var messageID: UUID
    @OptionGroup var options: GlobalOptions
    var method: String {
        "orbie.agents.stopWaiting"
    }

    func parameters() throws -> [String: JSONValue] {
        guard validOrbieAgentID(id) else { throw ValidationError("Use the Agent ID from the delegation or agents list.") }
        return ["id": .string(id), "messageID": .string(messageID.uuidString)]
    }
}

struct OrbieAgentsRestoreCommand: OrbieRPCCommand {
    static let configuration = CommandConfiguration(commandName: "restore")
    @Argument var id: String

    @OptionGroup var options: GlobalOptions
    var method: String {
        "orbie.agents.restore"
    }

    func parameters() throws -> [String: JSONValue] {
        guard validOrbieAgentID(id) else { throw ValidationError("Use an Agent ID from list.") }
        return ["id": .string(id)]
    }
}

struct OrbieAgentsOpenCommand: OrbieRPCCommand {
    static let configuration = CommandConfiguration(commandName: "open")
    @Argument var id: String

    @OptionGroup var options: GlobalOptions
    var method: String {
        "orbie.agents.open"
    }

    func parameters() throws -> [String: JSONValue] {
        guard validOrbieAgentID(id) else { throw ValidationError("Use an Agent ID from list.") }
        return ["id": .string(id)]
    }
}

struct OrbieWorkflowsRunsCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "runs")
    @Option(transform: parseOrbieUUID) var id: UUID?
    @OptionGroup var queryOptions: OrbieQueryOptions
    func run() throws {
        var p = try queryOptions.parameters()
        if let id {
            p["id"] = .string(id.uuidString)
        }
        try printResponse(executeRequest(method: "orbie.workflows.runs", params: p, options: queryOptions.options, timeoutSeconds: 30, responseLimit: 1_024 * 1_024), json: true)
    }
}

struct OrbieWorkflowsRunCommand: OrbieRPCCommand {
    static let configuration = CommandConfiguration(commandName: "run", abstract: "Read run status, current nodes, issues and verified results")
    @Argument(transform: parseOrbieUUID) var id: UUID
    @OptionGroup var options: GlobalOptions
    var method: String {
        "orbie.workflows.run"
    }

    func parameters() throws -> [String: JSONValue] {
        ["id": .string(id.uuidString)]
    }
}

struct OrbieWorkflowsInvocationsCommand: OrbieRPCCommand {
    static let configuration = CommandConfiguration(commandName: "invocations", abstract: "List paginated invocations for one workflow run")
    @Argument(transform: parseOrbieUUID) var runID: UUID
    @Option var offset = 0
    @Option var limit = 12
    @OptionGroup var options: GlobalOptions
    var method: String {
        "orbie.workflows.invocations"
    }

    func parameters() throws -> [String: JSONValue] {
        guard (1...24).contains(limit), (0...100_000).contains(offset) else {
            throw ValidationError("Use limit 1–24 and a nonnegative offset.")
        }
        return ["runID": .string(runID.uuidString), "offset": .int(offset), "limit": .int(limit)]
    }
}

struct OrbieWorkflowsTextCommand: OrbieRPCCommand {
    static let configuration = CommandConfiguration(commandName: "text", abstract: "Read paginated input or verified result text for one workflow invocation")
    @Argument(transform: parseOrbieUUID) var runID: UUID
    @Argument(transform: parseOrbieUUID) var invocationID: UUID
    @Option var part = "result"
    @Option var offset = 0
    @OptionGroup var options: GlobalOptions
    var method: String {
        "orbie.workflows.text"
    }

    func parameters() throws -> [String: JSONValue] {
        guard part == "result" || part == "input", offset >= 0 else {
            throw ValidationError("Use --part input|result and a nonnegative --offset.")
        }
        return [
            "runID": .string(runID.uuidString),
            "invocationID": .string(invocationID.uuidString),
            "part": .string(part),
            "offset": .int(offset),
        ]
    }
}

struct OrbieWorkflowsBackgroundResultCommand: OrbieRPCCommand {
    static let configuration = CommandConfiguration(commandName: "background-result", abstract: "Inspect an unaccepted background reply for one workflow invocation")
    @Argument(transform: parseOrbieUUID) var runID: UUID
    @Argument(transform: parseOrbieUUID) var invocationID: UUID
    @Option var offset = 0
    @OptionGroup var options: GlobalOptions
    var method: String {
        "orbie.workflows.backgroundResult"
    }

    func parameters() throws -> [String: JSONValue] {
        guard offset >= 0 else { throw ValidationError("Use a nonnegative --offset.") }
        return [
            "runID": .string(runID.uuidString),
            "invocationID": .string(invocationID.uuidString),
            "offset": .int(offset),
        ]
    }
}

struct OrbieWorkflowControlOptions: ParsableArguments {
    @Argument(transform: parseOrbieUUID) var id: UUID
    @Option var revision: Int
    func parameters() throws -> [String: JSONValue] {
        guard revision >= 1 else { throw ValidationError("Use the latest revision from show or run.") }
        return ["id": .string(id.uuidString), "revision": .int(revision)]
    }
}

struct OrbieWorkflowsStartCommand: OrbieRPCCommand {
    static let configuration = CommandConfiguration(commandName: "start")
    @Option(name: .customLong("parent-message-id"), transform: parseOrbieUUID) var parentMessageID: UUID?
    @Flag(name: .customLong("no-summarize")) var noSummarize = false
    @Flag(name: .long, help: "Notify when the workflow run completes or requires attention") var notify = false
    @Flag(name: .customLong("allow-directory-mismatch"), help: "Confirm running this workflow across differing role or target directories") var allowDirectoryMismatch = false
    @OptionGroup var target: OrbieWorkflowControlOptions
    @Option(transform: parseOrbieUUID) var requestID: UUID
    @Option var expiresAt: String
    @Option(help: "Initial task text for this run only") var task: String?
    @Option(help: "UTF-8 initial task file, at most 128 KiB") var taskFile: String?
    @Option(help: "JSON object mapping role UUIDs to complete agents discover entries or Host/window/pane targets, at most 64 KiB") var bindings: String?
    @Option(name: .customLong("launch-specs"), help: "JSON object mapping role UUIDs to AgentWorkflowAgentLaunchSpec auto-create configs, at most 64 KiB") var launchSpecs: String?
    @OptionGroup var options: GlobalOptions
    var method: String {
        "orbie.workflows.start"
    }

    func parameters() throws -> [String: JSONValue] {
        var p = try target.parameters()
        guard ISO8601DateFormatter().date(from: expiresAt) != nil else { throw ValidationError("Use an ISO-8601 --expires-at date.") }
        p["requestID"] = .string(requestID.uuidString)
        p["expiresAt"] = .string(expiresAt)
        if let parentMessageID {
            p["parentMessageID"] = .string(parentMessageID.uuidString)
        }
        if noSummarize {
            p["summarize"] = .bool(false)
        }
        if notify {
            p["notify"] = .bool(true)
        }
        if allowDirectoryMismatch {
            p["allowDirectoryMismatch"] = .bool(true)
        }
        guard task == nil || taskFile == nil else { throw ValidationError("Choose --task or --task-file.") }
        let text: String?
        if let taskFile {
            let data = try readWorkflowCLIFile(taskFile, maximumBytes: 128 * 1_024)
            guard let value = String(data: data, encoding: .utf8) else { throw ValidationError("The initial task file must be UTF-8.") }
            text = value
        } else {
            text = task
        }
        if let text {
            guard text.utf8.count <= 128 * 1_024 else { throw ValidationError("The initial task exceeds 128 KiB.") }
            p["initialInput"] = .object(["text": .string(text), "attachmentIDs": .array([])])
        }
        var boundRoleIDs = Set<UUID>()
        if let bindings {
            let value = try JSONDecoder().decode(JSONValue.self, from: readWorkflowCLIFile(bindings, maximumBytes: 64 * 1_024))
            guard case let .object(roles) = value, !roles.isEmpty else { throw ValidationError("Expected a nonempty role-to-target JSON object.") }
            var ids = Set<UUID>()
            var selections = 0
            for (key, entry) in roles {
                guard case let .object(agent) = entry else { throw ValidationError("Choose an Agent from discover.") }
                if agent["target"] != nil {
                    guard
                        agent["instanceID"]?.stringValue.flatMap(UUID.init(uuidString:)) != nil,
                        agent["runtimeID"]?.stringValue?.isEmpty == false, agent["conversationID"]?.stringValue != nil,
                        agent["project"]?.stringValue?.isEmpty == false else { throw ValidationError("Use the complete Agent entry from discover.") }
                    selections += 1
                }
                guard
                    let roleID = UUID(uuidString: key), ids.insert(roleID).inserted,
                    case let .object(fields) = agent["target"] ?? entry, Set(fields.keys) == ["hostID", "windowID", "paneID"],
                    fields.values.allSatisfy({ $0.stringValue.flatMap(UUID.init(uuidString:)) != nil }) else { throw ValidationError("Each role UUID needs a target containing hostID, windowID and paneID UUIDs.") }
            }
            guard selections == 0 || selections == roles.count else { throw ValidationError("Do not mix discover entries and targets.") }
            boundRoleIDs = ids
            p["roleBindings"] = value
        }
        if let launchSpecs {
            let value = try JSONDecoder().decode(JSONValue.self, from: readWorkflowCLIFile(launchSpecs, maximumBytes: 64 * 1_024))
            guard case let .object(roles) = value, !roles.isEmpty else { throw ValidationError("Expected a nonempty role-to-launch-spec JSON object.") }
            var ids = Set<UUID>()
            for (key, entry) in roles {
                guard let roleID = UUID(uuidString: key), ids.insert(roleID).inserted else {
                    throw ValidationError("Each launch-spec entry needs a distinct role UUID key.")
                }
                guard !boundRoleIDs.contains(roleID) else {
                    throw ValidationError("Role \(roleID.uuidString) cannot appear in both --bindings and --launch-specs.")
                }
                guard
                    case let .object(spec) = entry,
                    let pluginID = spec["pluginID"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
                    !pluginID.isEmpty else {
                    throw ValidationError("Each launch-spec entry must be an object with a nonempty pluginID.")
                }
            }
            p["roleLaunchSpecs"] = value
        }
        return p
    }
}

private func readWorkflowCLIFile(_ path: String, maximumBytes: Int) throws -> Data {
    let descriptor = Darwin.open(localCLIPath(path), O_RDONLY | O_NONBLOCK | O_CLOEXEC)
    guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
    defer { try? file.close() }
    var info = stat()
    guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { throw ValidationError("Choose a regular workflow input file.") }
    var data = Data()
    while let part = try file.read(upToCount: min(64 * 1_024, maximumBytes + 1 - data.count)), !part.isEmpty {
        data.append(part)
        guard data.count <= maximumBytes else { throw ValidationError("The workflow input file exceeds its size limit.") }
    }
    return data
}

struct OrbieWorkflowsPauseCommand: OrbieRPCCommand {
    static let configuration = CommandConfiguration(commandName: "pause")
    @OptionGroup var target: OrbieWorkflowControlOptions

    @OptionGroup var options: GlobalOptions
    var method: String {
        "orbie.workflows.pause"
    }

    func parameters() throws -> [String: JSONValue] {
        return try target.parameters()
    }
}

struct OrbieWorkflowsResumeCommand: OrbieRPCCommand {
    static let configuration = CommandConfiguration(commandName: "resume")
    @OptionGroup var target: OrbieWorkflowControlOptions

    @Option var expiresAt: String?
    @OptionGroup var options: GlobalOptions
    var method: String {
        "orbie.workflows.resume"
    }

    func parameters() throws -> [String: JSONValue] {
        var p = try target.parameters()
        if let expiresAt {
            guard ISO8601DateFormatter().date(from: expiresAt) != nil else { throw ValidationError("Use an ISO-8601 --expires-at date.") }
            p["expiresAt"] = .string(expiresAt)
        }
        return p
    }
}

struct OrbieWorkflowsEndCommand: OrbieRPCCommand {
    static let configuration = CommandConfiguration(commandName: "end")
    @OptionGroup var target: OrbieWorkflowControlOptions

    @OptionGroup var options: GlobalOptions
    var method: String {
        "orbie.workflows.end"
    }

    func parameters() throws -> [String: JSONValue] {
        return try target.parameters()
    }
}

struct OrbieWorkflowFileOptions: ParsableArguments {
    @Option(help: "JSON workflow definition on the Host, at most 256 KB") var file: String
    func parameters() throws -> [String: JSONValue] {
        let handle = try FileHandle(forReadingFrom: URL(fileURLWithPath: file))
        defer { try? handle.close() }
        let data = try handle.read(upToCount: 256 * 1_024 + 1) ?? Data()
        guard data.count <= 256 * 1_024 else { throw ValidationError("Workflow definition exceeds 256 KB.") }
        return try ["definition": JSONDecoder().decode(JSONValue.self, from: data)]
    }
}

struct OrbieWorkflowsValidateCommand: OrbieRPCCommand {
    static let configuration = CommandConfiguration(commandName: "validate", abstract: "Validate a definition without saving or starting it")
    @OptionGroup var input: OrbieWorkflowFileOptions
    @OptionGroup var options: GlobalOptions
    var method: String {
        "orbie.workflows.validate"
    }

    func parameters() throws -> [String: JSONValue] {
        try input.parameters()
    }
}

struct OrbieWorkflowsSaveCommand: OrbieRPCCommand {
    static let configuration = CommandConfiguration(commandName: "save", abstract: "Save a validated definition; does not start it")
    @OptionGroup var input: OrbieWorkflowFileOptions
    @Option var revision: Int?
    @Flag(name: .customLong("clear-working-directory"), help: "Clear an existing workflow target working directory") var clearWorkingDirectory = false
    @OptionGroup var options: GlobalOptions
    var method: String {
        "orbie.workflows.save"
    }

    func parameters() throws -> [String: JSONValue] {
        var p = try input.parameters()
        if let revision {
            p["revision"] = .int(revision)
        }
        if clearWorkingDirectory {
            p["clearWorkingDirectory"] = .bool(true)
        }
        return p
    }
}

private func parseOrbieUUID(_ raw: String) throws -> UUID {
    guard let id = UUID(uuidString: raw) else { throw ValidationError("Expected a UUID.") }
    return id
}
