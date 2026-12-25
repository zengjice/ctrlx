import ArgumentParser
import Foundation

struct AgentCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "agent",
        abstract: "Inspect and control coding Agents, models, permissions, and forks/handoffs",
        subcommands: [
            AgentRunCommand.self,
            AgentCurrentCommand.self,
            AgentInspectCommand.self,
            AgentReceiptCommand.self,
            AgentForkCommand.self,
            AgentSyncTitleCommand.self,
            AgentModelCommand.self,
            AgentYoloCommand.self,
            AgentTrustHooksCommand.self,
            AgentMarkHandledCommand.self,
            AgentRestartCommand.self,
            AgentRecoverCommand.self,
            AgentHandoffCommand.self,
            AgentFormCommand.self,
        ]
    )
}

func validateAgentScope(_ options: GlobalOptions) throws {
    guard options.pane == nil, options.room == nil, options.window == nil, options.remoteHostID == nil else {
        throw ValidationError("Agent authority comes from the calling process; target and --host overrides are not supported.")
    }
}

struct AgentInspectCommand: LocalRPCCommand {
    static let configuration = CommandConfiguration(
        commandName: "inspect",
        abstract: "Inspect any pane's Agent identity, control target, state, and open form"
    )
    @OptionGroup var options: GlobalOptions
    var method: String {
        "agent.inspect"
    }

    func parameters() throws -> [String: JSONValue] {
        guard options.room == nil, options.window == nil else {
            throw ValidationError("Use --pane (or omit inside tmux) to inspect a pane.")
        }
        var p: [String: JSONValue] = [:]
        if let pane = options.pane ?? options.callingPaneId {
            p["pane_id"] = .string(pane)
        }
        return p
    }
}

struct AgentSyncTitleCommand: LocalRPCCommand {
    static let configuration = CommandConfiguration(
        commandName: "sync-title",
        abstract: "Retry native Agent session title sync without renaming the tmux window again"
    )
    @Argument(help: "Window ID (session:index or @window)") var windowID: String
    @Argument(help: "Expected tab/session title") var title: String
    @Option(name: .customLong("conversation"), help: "Verified native conversation ID") var conversation: String
    @Option(name: .customLong("runtime"), help: "Verified Agent runtime ID") var runtime: String
    @Option(name: .customLong("plugin"), help: "Optional plugin ID") var plugin: String?
    @OptionGroup var options: GlobalOptions
    var method: String {
        "agent.title.sync"
    }

    func parameters() throws -> [String: JSONValue] {
        guard !windowID.isEmpty, !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, !conversation.isEmpty, !runtime.isEmpty else {
            throw ValidationError("Provide window ID, nonempty title, --conversation, and --runtime.")
        }
        var p: [String: JSONValue] = [
            "window_id": .string(windowID),
            "title": .string(title),
            "conversation_id": .string(conversation),
            "runtime_id": .string(runtime),
        ]
        if let plugin, !plugin.isEmpty {
            p["plugin_id"] = .string(plugin)
        }
        return p
    }
}

struct AgentModelCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "model",
        abstract: "Read and switch an Agent session's Model, Effort, and shortcut preferences",
        subcommands: [AgentModelListCommand.self, AgentModelSetCommand.self, AgentModelShortcutsCommand.self]
    )
}

struct AgentModelListCommand: LocalRPCCommand {
    static let configuration = CommandConfiguration(
        commandName: "list",
        abstract: "Read available models, efforts, current selection, and control transport"
    )
    @Flag(name: .long, help: "Force refresh from the Agent before returning") var refresh = false
    @OptionGroup var options: GlobalOptions
    var method: String {
        "agent.model.list"
    }

    var timeout: TimeInterval {
        25
    }

    func parameters() throws -> [String: JSONValue] {
        guard options.room == nil, options.window == nil else {
            throw ValidationError("Use --pane to target a specific Agent pane.")
        }
        var p: [String: JSONValue] = [:]
        if let pane = options.pane ?? options.callingPaneId {
            p["pane_id"] = .string(pane)
        }
        if refresh {
            p["refresh"] = .bool(true)
        }
        return p
    }
}

struct AgentModelSetCommand: LocalRPCCommand {
    static let configuration = CommandConfiguration(
        commandName: "set",
        abstract: "Switch next-turn Model/Effort for a verified Agent conversation (session-only)"
    )
    @Argument(help: "Model ID from `ctrlx agent model list`") var model: String
    @Option(name: .long, help: "Optional effort level") var effort: String?
    @Option(name: .customLong("expected-conversation"), help: "Verified conversation ID from model list (required)") var expectedConversation: String
    @Option(name: .customLong("expected-runtime"), help: "Optional expected runtime ID") var expectedRuntime: String?
    @Option(name: .customLong("expected-model"), help: "Optional expected current model ID") var expectedModel: String?
    @Option(name: .customLong("expected-effort"), help: "Optional expected current effort level") var expectedEffort: String?
    @OptionGroup var options: GlobalOptions
    var method: String {
        "agent.model.set"
    }

    var timeout: TimeInterval {
        30
    }

    func parameters() throws -> [String: JSONValue] {
        guard options.room == nil, options.window == nil else {
            throw ValidationError("Use --pane to target a specific Agent pane.")
        }
        guard !model.isEmpty, !expectedConversation.isEmpty else {
            throw ValidationError("Provide <model> and --expected-conversation from `ctrlx agent model list`.")
        }
        var p: [String: JSONValue] = [
            "model": .string(model),
            "expected_conversation_id": .string(expectedConversation),
        ]
        if let pane = options.pane ?? options.callingPaneId {
            p["pane_id"] = .string(pane)
        }
        if let effort {
            p["effort"] = .string(effort)
        }
        if let expectedRuntime, !expectedRuntime.isEmpty {
            p["expected_runtime_id"] = .string(expectedRuntime)
        }
        if let expectedModel, !expectedModel.isEmpty {
            p["expected_model"] = .string(expectedModel)
            if let expectedEffort {
                p["expected_effort"] = .string(expectedEffort)
            }
        }
        return p
    }
}

struct AgentModelShortcutsCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "shortcuts",
        abstract: "Show, hide, or replace hidden Model/Effort shortcut preferences for a pane"
    )
    @Argument(help: "Optional action: show or hide (omit to replace with --hide-model/--hide-effort)") var action: String?
    @Option(name: .customLong("model"), parsing: .singleValue, help: "Model ID to show or hide (repeatable)") var models: [String] = []
    @Option(name: .customLong("effort"), parsing: .singleValue, help: "Effort level to show or hide (repeatable)") var efforts: [String] = []
    @Option(name: .customLong("hide-model"), help: "Model ID to hide (repeatable)") var hiddenModels: [String] = []
    @Option(name: .customLong("hide-effort"), help: "Effort level to hide (repeatable)") var hiddenEfforts: [String] = []
    @OptionGroup var options: GlobalOptions

    func validate() throws {
        guard options.room == nil, options.window == nil else {
            throw ValidationError("Use --pane to target a specific Agent pane.")
        }
        if let action {
            let lowered = action.lowercased()
            guard lowered == "show" || lowered == "hide" else {
                throw ValidationError("Action must be 'show' or 'hide'.")
            }
        }
    }

    func resolvedHiddenSets(currentHiddenModels: Set<String> = [], currentHiddenEfforts: Set<String> = []) -> (models: [String], efforts: [String]) {
        guard let action = action?.lowercased() else {
            return (
                Array(Set(hiddenModels + models)).sorted(),
                Array(Set(hiddenEfforts + efforts)).sorted()
            )
        }
        if action == "hide" {
            let nextModels = currentHiddenModels.union(models).union(hiddenModels)
            let nextEfforts = currentHiddenEfforts.union(efforts).union(hiddenEfforts)
            return (nextModels.sorted(), nextEfforts.sorted())
        }
        // action == "show": unhide specified items, or clear all hidden items when none specified.
        let toShowModels = Set(models + hiddenModels)
        let toShowEfforts = Set(efforts + hiddenEfforts)
        if toShowModels.isEmpty && toShowEfforts.isEmpty {
            return ([], [])
        }
        return (
            currentHiddenModels.subtracting(toShowModels).sorted(),
            currentHiddenEfforts.subtracting(toShowEfforts).sorted()
        )
    }

    func run() throws {
        var currentModels = Set<String>()
        var currentEfforts = Set<String>()
        var inspectParams: [String: JSONValue] = [:]
        if let pane = options.pane ?? options.callingPaneId {
            inspectParams["pane_id"] = .string(pane)
        }
        let loweredAction = action?.lowercased()
        let hideAllShortcutItems = loweredAction == "hide"
            && models.isEmpty
            && hiddenModels.isEmpty
            && efforts.isEmpty
            && hiddenEfforts.isEmpty

        if loweredAction != nil {
            // Never swallow read failures with `try?` — a failed inspect must abort
            // with zero writes instead of overwriting existing hidden preferences (R43).
            let inspect = try executeRequest(method: "agent.inspect", params: inspectParams, options: options, timeoutSeconds: 15)
            guard inspect.ok else {
                throw ExitCode.failure
            }
            if case let .object(shortcuts) = inspect.result?["model_shortcuts"] {
                currentModels = Set(shortcuts["hidden_models"]?.arrayValue?.compactMap(\.stringValue) ?? [])
                currentEfforts = Set(shortcuts["hidden_efforts"]?.arrayValue?.compactMap(\.stringValue) ?? [])
            }
        }

        let next: (models: [String], efforts: [String])
        if hideAllShortcutItems {
            // `agent model shortcuts hide --pane %N` with no filters hides every model and
            // effort in the pane's catalog (the active selection remains shown per contract, R44).
            let listResponse = try executeRequest(method: "agent.model.list", params: inspectParams, options: options, timeoutSeconds: 30)
            guard listResponse.ok else {
                throw ExitCode.failure
            }
            var catalogModels = currentModels
            var catalogEfforts = currentEfforts
            if case let .array(catalog) = listResponse.result?["models"] {
                for item in catalog {
                    guard case let .object(modelObj) = item else { continue }
                    if let id = modelObj["id"]?.stringValue, !id.isEmpty {
                        catalogModels.insert(id)
                    }
                    if case let .array(effortsArr) = modelObj["efforts"] {
                        for eff in effortsArr {
                            if let effName = eff.stringValue, !effName.isEmpty {
                                catalogEfforts.insert(effName)
                            }
                        }
                    }
                }
            }
            next = (catalogModels.sorted(), catalogEfforts.sorted())
        } else {
            next = resolvedHiddenSets(currentHiddenModels: currentModels, currentHiddenEfforts: currentEfforts)
        }

        var p: [String: JSONValue] = [
            "hidden_models": .array(next.models.map(JSONValue.string)),
            "hidden_efforts": .array(next.efforts.map(JSONValue.string)),
        ]
        if let pane = options.pane ?? options.callingPaneId {
            p["pane_id"] = .string(pane)
        }
        let response = try executeLocalRequest(method: "agent.model.shortcuts", params: p, options: options)
        printResponse(response, json: options.json, method: "agent.model.shortcuts")
    }
}

struct AgentYoloCommand: LocalRPCCommand {
    static let configuration = CommandConfiguration(
        commandName: "yolo",
        abstract: "Inspect or toggle YOLO auto-approve mode (status|on|off; enabling requires Host confirmation)"
    )
    @Argument(help: "status, on, or off") var mode = "status"
    @OptionGroup var options: GlobalOptions
    var method: String {
        mode.lowercased() == "status" ? "agent.yolo.get" : "agent.yolo.set"
    }

    var timeout: TimeInterval {
        mode.lowercased() == "on" ? 90 : 30
    }

    func parameters() throws -> [String: JSONValue] {
        guard options.room == nil, options.window == nil else {
            throw ValidationError("Use --pane to target a specific Agent pane.")
        }
        var p: [String: JSONValue] = [:]
        if let pane = options.pane ?? options.callingPaneId {
            p["pane_id"] = .string(pane)
        }
        switch mode.lowercased() {
        case "status":
            return p
        case "on",
             "true",
             "1":
            p["enabled"] = .bool(true)
            return p
        case "off",
             "false",
             "0":
            p["enabled"] = .bool(false)
            return p
        default:
            throw ValidationError("Use status, on, or off.")
        }
    }
}

struct AgentTrustHooksCommand: LocalRPCCommand {
    static let configuration = CommandConfiguration(
        commandName: "trust-hooks",
        abstract: "Approve pending Agent hooks on a pane (requires Host confirmation)"
    )
    @Flag(name: .customLong("no-refresh"), help: "Skip refreshing hooks when already trusted") var noRefresh = false
    @OptionGroup var options: GlobalOptions
    var method: String {
        "agent.hooks.trust"
    }

    var timeout: TimeInterval {
        90
    }

    func parameters() throws -> [String: JSONValue] {
        guard options.room == nil, options.window == nil else {
            throw ValidationError("Use --pane to target a specific Agent pane.")
        }
        var p: [String: JSONValue] = ["refresh_if_trusted": .bool(!noRefresh)]
        if let pane = options.pane ?? options.callingPaneId {
            p["pane_id"] = .string(pane)
        }
        return p
    }
}

struct AgentMarkHandledCommand: LocalRPCCommand {
    static let configuration = CommandConfiguration(
        commandName: "mark-handled",
        abstract: "Clear needs-attention state for a pane or room"
    )
    @OptionGroup var options: GlobalOptions
    var method: String {
        "agent.mark_handled"
    }

    func parameters() throws -> [String: JSONValue] {
        guard options.window == nil else {
            throw ValidationError("Use --pane or --room, not --window.")
        }
        if let room = options.room {
            return ["room": .string(room)]
        }
        var p: [String: JSONValue] = [:]
        if let pane = options.pane ?? options.callingPaneId {
            p["pane_id"] = .string(pane)
        }
        return p
    }
}

struct AgentRestartCommand: LocalRPCCommand {
    static let configuration = CommandConfiguration(
        commandName: "restart",
        abstract: "Restart and resume a verified running Agent session"
    )
    @Flag(name: .long, help: "Log out before resuming where supported") var logout = false
    @Option(name: .customLong("request-id"), help: "Optional stable retry UUID") var requestID: String?
    @OptionGroup var options: GlobalOptions
    var method: String {
        "agent.restart"
    }

    var timeout: TimeInterval {
        60
    }

    func parameters() throws -> [String: JSONValue] {
        guard options.room == nil, options.window == nil else {
            throw ValidationError("Use --pane to target a specific Agent pane.")
        }
        var p: [String: JSONValue] = ["logout": .bool(logout)]
        if let pane = options.pane ?? options.callingPaneId {
            p["pane_id"] = .string(pane)
        }
        if let requestID {
            guard let id = UUID(uuidString: requestID) else { throw ValidationError("--request-id must be a valid UUID.") }
            p["request_id"] = .string(id.uuidString)
        }
        return p
    }
}

struct AgentRecoverCommand: LocalRPCCommand {
    static let configuration = CommandConfiguration(
        commandName: "recover",
        abstract: "Recover a crashed/stopped workspace pane (resume or shell)"
    )
    @Argument(help: "resume or shell") var action: String
    @OptionGroup var options: GlobalOptions
    var method: String {
        "agent.recover"
    }

    var timeout: TimeInterval {
        60
    }

    func parameters() throws -> [String: JSONValue] {
        guard options.room == nil, options.window == nil else {
            throw ValidationError("Use --pane to target a specific pane.")
        }
        guard ["resume", "shell"].contains(action.lowercased()) else {
            throw ValidationError("Choose resume or shell.")
        }
        var p: [String: JSONValue] = ["action": .string(action.lowercased())]
        if let pane = options.pane ?? options.callingPaneId {
            p["pane_id"] = .string(pane)
        }
        return p
    }
}

struct AgentHandoffCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "handoff",
        abstract: "Manage cross-Agent handoff delivery",
        subcommands: [AgentHandoffRetryCommand.self]
    )
}

struct AgentHandoffRetryCommand: LocalRPCCommand {
    static let configuration = CommandConfiguration(
        commandName: "retry",
        abstract: "Retry a timed-out Agent handoff prompt delivery"
    )
    @Option(name: .customLong("handoff-id"), help: "Optional handoff UUID") var handoffID: String?
    @Option(name: .customLong("request-id"), help: "Optional stable retry UUID") var requestID: String?
    @OptionGroup var options: GlobalOptions
    var method: String {
        "agent.handoff.retry"
    }

    var timeout: TimeInterval {
        60
    }

    func parameters() throws -> [String: JSONValue] {
        guard options.room == nil, options.window == nil else {
            throw ValidationError("Use --pane to target a specific Agent pane.")
        }
        var p: [String: JSONValue] = [:]
        if let pane = options.pane ?? options.callingPaneId {
            p["pane_id"] = .string(pane)
        }
        if let handoffID {
            guard let id = UUID(uuidString: handoffID) else { throw ValidationError("--handoff-id must be a valid UUID.") }
            p["handoff_id"] = .string(id.uuidString)
        }
        if let requestID {
            guard let id = UUID(uuidString: requestID) else { throw ValidationError("--request-id must be a valid UUID.") }
            p["request_id"] = .string(id.uuidString)
        }
        return p
    }
}

struct AgentFormCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "form",
        abstract: "Inspect and respond to open Agent permission, plan, or question forms",
        subcommands: [AgentFormListCommand.self, AgentFormRespondCommand.self]
    )
}

struct AgentFormListCommand: LocalRPCCommand {
    static let configuration = CommandConfiguration(
        commandName: "list",
        abstract: "List open Agent forms (optionally filtered by --pane)"
    )
    @OptionGroup var options: GlobalOptions
    var method: String {
        "agent.form.list"
    }

    func parameters() throws -> [String: JSONValue] {
        guard options.room == nil, options.window == nil else {
            throw ValidationError("Use --pane to filter forms to one pane.")
        }
        var p: [String: JSONValue] = [:]
        if let pane = options.pane {
            p["pane_id"] = .string(pane)
        }
        return p
    }
}

struct AgentFormRespondCommand: LocalRPCCommand {
    static let configuration = CommandConfiguration(
        commandName: "respond",
        abstract: "Submit a structured response to an open Agent form (requires Host confirmation)"
    )
    @Option(name: .customLong("request-id"), help: "Exact request_id from `ctrlx agent form list`") var requestID: String
    @Option(name: .long, help: "Decision: allow, deny, approve, or reject") var decision: String?
    @Flag(name: .long, help: "Shorthand for --decision allow") var allow = false
    @Flag(name: .long, help: "Shorthand for --decision deny") var deny = false
    @Flag(name: .long, help: "Shorthand for --decision approve") var approve = false
    @Flag(name: .long, help: "Shorthand for --decision reject") var reject = false
    @Option(name: .customLong("suggestion-id"), help: "Optional permission suggestion ID") var suggestionID: String?
    @Option(name: .customLong("choice"), help: "Selected question option ID (repeatable)") var choices: [String] = []
    @Option(name: .long, help: "Optional text feedback, answer, or edited plan") var text: String?
    @Option(name: .customLong("answers-json"), help: "Structured JSON array of QuestionAnswer objects") var answersJSON: String?
    @OptionGroup var options: GlobalOptions
    var method: String {
        "agent.form.respond"
    }

    var timeout: TimeInterval {
        90
    }

    func parameters() throws -> [String: JSONValue] {
        guard options.room == nil, options.window == nil else {
            throw ValidationError("Use --pane to target the pane with the open form.")
        }
        guard !requestID.isEmpty else {
            throw ValidationError("--request-id is required.")
        }
        let flagDecisions: [String] = [
            allow ? "allow" : nil,
            deny ? "deny" : nil,
            approve ? "approve" : nil,
            reject ? "reject" : nil,
        ].compactMap { $0 }
        guard flagDecisions.count + (decision != nil ? 1 : 0) <= 1 else {
            throw ValidationError("Specify at most one of --decision, --allow, --deny, --approve, or --reject.")
        }
        var p: [String: JSONValue] = ["request_id": .string(requestID)]
        if let pane = options.pane ?? options.callingPaneId {
            p["pane_id"] = .string(pane)
        }
        if let resolvedDecision = decision ?? flagDecisions.first {
            p["decision"] = .string(resolvedDecision)
        }
        if let suggestionID {
            p["suggestion_id"] = .string(suggestionID)
        }
        if !choices.isEmpty {
            p["choices"] = .array(choices.map(JSONValue.string))
        }
        if let text {
            p["text"] = .string(text)
        }
        if let answersJSON {
            let decoded = try JSONDecoder().decode(JSONValue.self, from: Data(answersJSON.utf8))
            p["answers"] = decoded
        }
        return p
    }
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
    static let configuration = CommandConfiguration(commandName: "start", abstract: "Create a new native fork or handoff; reuse --request-id after a timeout", discussion: "Run prepare first. --target-agent selects a cross-Agent handoff; --context uses portable history even for the same Agent. The original Agent keeps running. Native Fork inherits the verified source model/effort by default (including across subscription accounts) unless --default-configuration or --model/--effort is supplied.")
    @Option(help: "Stable retry UUID, generated once for this operation") var requestID: String
    @Option(help: "Verified source sessionID from agent current/fork prepare") var conversation: String
    @Option(help: "New window name") var name: String?
    @Option(help: "Target plugin ID; omitted keeps the source Agent type") var targetAgent: String?
    @Flag(help: "Use portable context for a same-Agent fork") var context = false
    @Option(help: "Target Provider ID from prepare") var provider: String?
    @Flag(help: "Use the target account/CLI default model and reasoning effort instead of inheriting source settings") var defaultConfiguration = false
    @Option(help: "Custom model ID for native Fork") var model: String?
    @Option(help: "Custom reasoning effort for native Fork (inherits source model when --model is omitted)") var effort: String?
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
        if defaultConfiguration && (model != nil || effort != nil) {
            throw ValidationError("--default-configuration cannot be combined with --model or --effort.")
        }
        // CLI cannot inspect the caller's verified pluginID offline, so only
        // --context and --return-to are definitely handoffs here; an explicit
        // --target-agent (which may match the source Agent for native Fork) is
        // forwarded and adjudicated by the Host against the verified source (R15).
        let isDefiniteHandoff = context || returnTo != nil
        if isDefiniteHandoff && (model != nil || effort != nil) {
            throw ValidationError("--model and --effort are only supported for native Fork, not cross-Agent or context handoff.")
        }
        var p: [String: JSONValue] = ["request_id": .string(id.uuidString), "conversation_id": .string(conversation)]
        for (key, value) in [("name", name), ("target_agent", targetAgent), ("provider", provider), ("model", model), ("effort", effort), ("directory", directory.map(localCLIPath)), ("worktree", worktree), ("expected_head", expectedHead), ("prompt", prompt), ("return_to", returnTo)] {
            if let value {
                guard !value.isEmpty else { throw ValidationError("\(key) must not be empty.") }
                p[key] = .string(value)
            }
        }
        p["context"] = .bool(context)
        if !isDefiniteHandoff {
            if model != nil {
                p["model_policy"] = .string("custom")
                p["inherit_configuration"] = .bool(false)
            } else if effort != nil {
                p["model_policy"] = .string("inherit_source")
                p["inherit_configuration"] = .bool(false)
            } else if defaultConfiguration {
                p["default_configuration"] = .bool(true)
                p["inherit_configuration"] = .bool(false)
            } else if provider != nil {
                p["inherit_configuration"] = .bool(false)
            } else if targetAgent == nil {
                p["inherit_configuration"] = .bool(true)
            }
        } else {
            p["inherit_configuration"] = .bool(false)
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
