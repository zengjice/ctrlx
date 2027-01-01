import ArgumentParser
import Foundation

struct WorkflowCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "workflow",
        abstract: "Inspect, orchestrate, approve, or participate in CtrlX Workflows",
        subcommands: [
            // Tier 1 participant commands (calling Agent only)
            WorkflowStatusCommand.self,
            WorkflowFinishCommand.self,
            WorkflowExitLoopCommand.self,
            WorkflowReturnToLoopCommand.self,
            WorkflowCompleteStepCommand.self,
            WorkflowAttachmentsCommand.self,
            // Tier 0 operator read & Tier 3A/3B operator management commands
            WorkflowLaunchCatalogCommand.self,
            WorkflowListCommand.self,
            WorkflowShowCommand.self,
            WorkflowRunsCommand.self,
            WorkflowRunCommand.self,
            WorkflowInvocationsCommand.self,
            WorkflowTextCommand.self,
            WorkflowApprovalsCommand.self,
            WorkflowBackgroundResultCommand.self,
            WorkflowValidateCommand.self,
            WorkflowSaveCommand.self,
            WorkflowDeleteCommand.self,
            WorkflowStartCommand.self,
            WorkflowPauseCommand.self,
            WorkflowResumeCommand.self,
            WorkflowRenewCommand.self,
            WorkflowRemindCommand.self,
            WorkflowEndCommand.self,
            WorkflowDeleteRunCommand.self,
            WorkflowAcceptBackgroundCommand.self,
            WorkflowApproveCommand.self,
            WorkflowRejectCommand.self,
            WorkflowAttachmentCommand.self,
        ]
    )
}

struct WorkflowStatusCommand: LocalRPCCommand {
    static let configuration = CommandConfiguration(commandName: "status", abstract: "Read the current Agent's invocation state and completion requests")
    @Option(name: .long) var invocation: String
    @OptionGroup var options: GlobalOptions
    var method: String {
        "workflow.status"
    }

    func parameters() throws -> [String: JSONValue] {
        try rejectRemoteHost(options, command: "workflow status")
        guard options.pane == nil, options.room == nil, options.window == nil, let id = UUID(uuidString: invocation) else { throw ValidationError("Use the invocation UUID supplied with this task; target overrides cannot grant authority.") }
        return ["invocationId": .string(id.uuidString)]
    }
}

struct WorkflowAttachmentsCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "attachments", abstract: "Get verified files authorized for this Agent invocation",
        discussion: """
        Returns authorized Host-local paths, media types and checksums for the current invocation. Read returned images with an image-reading tool and text files with a file-reading tool; the listing itself contains metadata, not image pixels.
        If a file cannot be read, report the limitation. Audio and video require a supported conversion. Use only the invocation UUID supplied with this task.
        """
    )

    @Option(name: .long, help: "Invocation UUID supplied with this workflow task") var invocation: String
    @OptionGroup var options: GlobalOptions

    func parameters() throws -> [String: JSONValue] {
        try rejectRemoteHost(options, command: "workflow attachments")
        guard options.pane == nil, options.room == nil, options.window == nil else {
            throw ValidationError("Workflow authority comes from the calling Agent; target overrides are not supported.")
        }
        guard let id = UUID(uuidString: invocation) else {
            throw ValidationError("--invocation must be the UUID supplied with this workflow task.")
        }
        return ["invocationId": .string(id.uuidString)]
    }

    func run() throws {
        let response = try executeRequest(
            method: "workflow.attachments",
            params: parameters(),
            options: options,
            timeoutSeconds: 30,
            responseLimit: 256 * 1_024
        )
        printResponse(response, json: true)
    }
}

struct WorkflowFinishCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "finish",
        abstract: "Request completion of the entire authorized workflow",
        discussion: """
        Available only when the current step grants completion permission. The Host validates the calling Agent, invocation and grant; knowing a UUID does not grant authority.
        Completion conditions come from the workflow's configured task or step instructions. This command does not define business criteria.
        Success records a completion request. The workflow completes after the Host verifies the current turn's final result. A paused workflow remains paused until an operator continues it. This command does not kill Agents.
        """
    )

    @OptionGroup var request: WorkflowTerminationOptions

    func parameters() throws -> [String: JSONValue] {
        try request.parameters()
    }

    func run() throws {
        try request.request("workflow.finish")
    }
}

struct WorkflowExitLoopCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "exit-loop",
        abstract: "Continue to the configured after-loop step",
        discussion: "Call from the authorized step when its configured exit condition is met, then provide the final result. The Host verifies that result before handing it to the after-loop step."
    )

    @OptionGroup var request: WorkflowTerminationOptions

    func run() throws {
        try request.request("workflow.exitLoop")
    }
}

struct WorkflowReturnToLoopCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "return-to-loop",
        abstract: "Return from acceptance verification to same-round triage in the loop",
        discussion: "Call from the authorized Verify test cases step when any mandatory test case fails (including P3), then provide the structured failure report. The Host verifies that report before returning to same-round Judge findings."
    )

    @OptionGroup var request: WorkflowTerminationOptions

    func parameters() throws -> [String: JSONValue] {
        try request.parameters()
    }

    func run() throws {
        try request.request("workflow.returnToLoop")
    }
}

struct WorkflowTerminationOptions: ParsableArguments {
    @Option(name: .long, help: "Invocation UUID supplied with this workflow task") var invocation: String

    @Option(name: .long, help: "Why the configured condition is met") var reason: String

    @OptionGroup var options: GlobalOptions

    func parameters() throws -> [String: JSONValue] {
        try rejectRemoteHost(options, command: "workflow finish/exit-loop")
        guard options.pane == nil, options.room == nil, options.window == nil else {
            throw ValidationError("Workflow authority comes from the calling Agent; target overrides are not supported.")
        }
        guard let id = UUID(uuidString: invocation) else {
            throw ValidationError("--invocation must be the UUID supplied with this workflow task.")
        }
        guard !reason.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, reason.utf8.count <= 8_192 else {
            throw ValidationError("--reason must contain 1–8192 UTF-8 bytes of nonblank text.")
        }
        return ["invocationId": .string(id.uuidString), "reason": .string(reason)]
    }

    func request(_ method: String) throws {
        let response = try executeRequest(
            method: method, params: parameters(), options: options,
            timeoutSeconds: 30, responseLimit: 64 * 1_024
        )
        if options.json {
            printResponse(response, json: true)
        } else if let message = response.result?["message"]?.stringValue {
            print(message)
        }
    }
}

struct WorkflowCompleteStepCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "complete-step", abstract: "Complete the current multi-reply workflow step",
        discussion: "Call from the current Agent turn when the configured step task is complete, then provide its final result. Proposals and discussion can end without this command. Steps configured to complete when the reply ends return an informational success without changing workflow state. The Host still verifies the final reply. This does not end the entire workflow."
    )

    @Option(name: .long, help: "Invocation UUID supplied with this workflow task") var invocation: String
    @OptionGroup var options: GlobalOptions

    func parameters() throws -> [String: JSONValue] {
        try rejectRemoteHost(options, command: "workflow complete-step")
        guard options.pane == nil, options.room == nil, options.window == nil else {
            throw ValidationError("Workflow authority comes from the calling Agent; target overrides are not supported.")
        }
        guard let id = UUID(uuidString: invocation) else {
            throw ValidationError("--invocation must be the UUID supplied with this workflow task.")
        }
        return ["invocationId": .string(id.uuidString)]
    }

    func run() throws {
        let response = try executeRequest(method: "workflow.completeStep", params: parameters(), options: options, timeoutSeconds: 30, responseLimit: 64 * 1_024)
        printResponse(response, json: options.json)
    }
}

// MARK: - Operator Workflow Commands (Tier 0 read, Tier 3A write, Tier 3B approval)

private func requireWorkflowUUID(_ value: String, label: String) throws -> String {
    guard let id = UUID(uuidString: value) else {
        throw ValidationError("\(label) must be a valid UUID.")
    }
    return id.uuidString
}

private func readWorkflowDefinitionJSON(_ file: String) throws -> JSONValue {
    let path = localCLIPath(file)
    let data = try Data(contentsOf: URL(fileURLWithPath: path))
    guard data.count <= 256 * 1_024 else {
        throw ValidationError("Workflow definition exceeds 256 KiB.")
    }
    return try JSONDecoder().decode(JSONValue.self, from: data)
}

struct WorkflowLaunchCatalogCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "launch-catalog",
        abstract: "Inspect workflow-capable engines, rooms, and launch models for auto-created roles"
    )
    @Option(name: .customLong("plugin-id"), help: "Inspect launch models for a specific engine plugin ID") var pluginID: String?
    @Option(name: .customLong("provider-id"), help: "Inspect a specific provider ID (requires --plugin-id)") var providerID: String?
    @Option(name: .customLong("working-directory"), help: "Optional target directory for project-bound provider model discovery") var workingDirectory: String?
    @Flag(name: .long, help: "Bypass the Host model catalog cache") var refresh = false
    @OptionGroup var options: GlobalOptions

    func parameters() throws -> [String: JSONValue] {
        if let pluginID, pluginID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            throw ValidationError("--plugin-id must be nonempty.")
        }
        if let providerID, providerID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || pluginID == nil {
            throw ValidationError("Specify --plugin-id alongside a nonempty --provider-id.")
        }
        var params: [String: JSONValue] = [:]
        if let pluginID {
            params["plugin_id"] = .string(pluginID)
        }
        if let providerID {
            params["provider_id"] = .string(providerID)
        }
        if let workingDirectory {
            let trimmed = workingDirectory.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else {
                throw ValidationError("--working-directory must be nonempty.")
            }
            params["working_directory"] = .string(trimmed)
        }
        if refresh {
            params["refresh"] = .bool(true)
        }
        return params
    }

    func run() throws {
        let response = try executeRequest(method: "workflow.launch_catalog", params: parameters(), options: options, timeoutSeconds: 30)
        printResponse(response, json: options.json)
    }
}

struct WorkflowListCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "list", abstract: "List saved workflow definitions")
    @Option(name: .long, help: "Filter workflows by name, scenario, or tag substring") var query: String?
    @Option(name: .long, help: "Filter workflows by exact tag") var tag: String?
    @Option(name: .long, help: "Maximum items to return") var limit: Int?
    @Option(name: .long, help: "Pagination offset") var offset = 0
    @OptionGroup var options: GlobalOptions

    func parameters() throws -> [String: JSONValue] {
        guard offset >= 0 else { throw ValidationError("--offset must be nonnegative.") }
        if let limit, limit < 1 {
            throw ValidationError("--limit must be >= 1.")
        }
        var params: [String: JSONValue] = ["offset": .int(offset)]
        if let query, !query.isEmpty {
            params["query"] = .string(query)
        }
        if let tag, !tag.isEmpty {
            params["tag"] = .string(tag)
        }
        if let limit {
            params["limit"] = .int(limit)
        }
        return params
    }

    func run() throws {
        let response = try executeRequest(method: "workflow.list", params: parameters(), options: options, timeoutSeconds: 30)
        printResponse(response, json: options.json, method: "workflow.list")
    }
}

struct WorkflowShowCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "show", abstract: "Show one workflow definition by UUID")
    @Argument(help: "Workflow definition UUID") var id: String
    @Flag(help: "Preview with local commit step enabled (built-in development presets only)") var commit = false
    @Flag(help: "Preview with acceptance testing (Design & Verify test cases + QA role) enabled (built-in development presets only)") var acceptance = false
    @Flag(help: "Preview with human approval & publication steps enabled (built-in Release preset only)") var publish = false
    @Flag(name: .customLong("no-artifacts"), help: "Preview without artifact verification (requires --publish on built-in Release preset)") var noArtifacts = false
    @OptionGroup var options: GlobalOptions

    func parameters() throws -> [String: JSONValue] {
        guard !((commit || acceptance) && publish) else {
            throw ValidationError("Choose development options (--commit / --acceptance) or --publish, not both.")
        }
        guard !noArtifacts || publish else {
            throw ValidationError("--no-artifacts requires --publish.")
        }
        var params: [String: JSONValue] = try ["id": .string(requireWorkflowUUID(id, label: "id"))]
        if commit {
            params["commit"] = .bool(true)
        }
        if acceptance {
            params["acceptance"] = .bool(true)
        }
        if publish {
            params["publish"] = .bool(true)
        }
        if noArtifacts {
            params["requires_artifacts"] = .bool(false)
        }
        return params
    }

    func run() throws {
        let response = try executeRequest(method: "workflow.show", params: parameters(), options: options, timeoutSeconds: 30, responseLimit: 1_024 * 1_024)
        printResponse(response, json: options.json, method: "workflow.show")
    }
}

struct WorkflowRunsCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "runs", abstract: "List workflow runs")
    @Argument(help: "Optional workflow definition UUID filter") var workflowID: String?
    @Option(name: .customLong("definition-id"), help: "Filter runs by workflow definition UUID") var definitionID: String?
    @Option(name: .customLong("room-id"), help: "Filter runs by Room UUID") var roomID: String?
    @Option(name: .long, help: "Maximum runs to return") var limit: Int?
    @Option(name: .long, help: "Pagination offset") var offset = 0
    @OptionGroup var options: GlobalOptions

    func parameters() throws -> [String: JSONValue] {
        guard offset >= 0 else { throw ValidationError("--offset must be nonnegative.") }
        if let limit, limit < 1 {
            throw ValidationError("--limit must be >= 1.")
        }
        if workflowID != nil && definitionID != nil && workflowID != definitionID {
            throw ValidationError("Specify either positional <workflow_id> or --definition-id, not conflicting values.")
        }
        var params: [String: JSONValue] = ["offset": .int(offset)]
        if let filter = workflowID ?? definitionID {
            params["definition_id"] = try .string(requireWorkflowUUID(filter, label: "workflow_id"))
        }
        if let roomID {
            params["room_id"] = try .string(requireWorkflowUUID(roomID, label: "--room-id"))
        }
        if let limit {
            params["limit"] = .int(limit)
        }
        return params
    }

    func run() throws {
        let response = try executeRequest(method: "workflow.runs", params: parameters(), options: options, timeoutSeconds: 30, responseLimit: 1_024 * 1_024)
        printResponse(response, json: options.json, method: "workflow.runs")
    }
}

struct WorkflowRunCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "run", abstract: "Inspect one workflow run state")
    @Argument(help: "Workflow run UUID") var id: String
    @OptionGroup var options: GlobalOptions

    func run() throws {
        let uuid = try requireWorkflowUUID(id, label: "id")
        let response = try executeRequest(method: "workflow.run", params: ["id": .string(uuid)], options: options, timeoutSeconds: 30, responseLimit: 1_024 * 1_024)
        printResponse(response, json: options.json, method: "workflow.run")
    }
}

struct WorkflowInvocationsCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "invocations", abstract: "List invocations for a workflow run")
    @Argument(help: "Workflow run UUID") var runID: String
    @Option(name: .long, help: "Pagination offset") var offset = 0
    @OptionGroup var options: GlobalOptions

    func run() throws {
        guard offset >= 0 else { throw ValidationError("--offset must be nonnegative.") }
        let uuid = try requireWorkflowUUID(runID, label: "run_id")
        let response = try executeRequest(method: "workflow.invocations", params: ["run_id": .string(uuid), "offset": .int(offset)], options: options, timeoutSeconds: 30, responseLimit: 1_024 * 1_024)
        printResponse(response, json: options.json, method: "workflow.invocations")
    }
}

struct WorkflowTextCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "text", abstract: "Read paginated input or verified result text of an invocation")
    @Argument(help: "Workflow run UUID") var runID: String
    @Argument(help: "Invocation UUID (or pass --invocation)") var positionalInvocationID: String?
    @Option(name: .long, help: "Invocation UUID (alias for positional invocation_id)") var invocation: String?
    @Option(name: .long, help: "Text part: result (default) or input") var part: String?
    @Option(name: .long, help: "Alias for --part: result or input") var kind: String?
    @Option(name: .long, help: "UTF-8 byte offset") var offset = 0
    @OptionGroup var options: GlobalOptions

    func parameters() throws -> [String: JSONValue] {
        if let positionalInvocationID, let invocation, positionalInvocationID != invocation {
            throw ValidationError("Specify either positional <invocation_id> or --invocation, not conflicting values.")
        }
        guard let rawInvocation = invocation ?? positionalInvocationID, !rawInvocation.isEmpty else {
            throw ValidationError("Specify an invocation UUID (positional or via --invocation <uuid>).")
        }
        if let part, let kind, part != kind {
            throw ValidationError("Specify either --part or --kind, not conflicting values.")
        }
        let effectivePart = part ?? kind ?? "result"
        guard effectivePart == "result" || effectivePart == "input" else {
            throw ValidationError("--part/--kind must be 'result' or 'input'.")
        }
        guard offset >= 0 else { throw ValidationError("--offset must be nonnegative.") }
        return try [
            "run_id": .string(requireWorkflowUUID(runID, label: "run_id")),
            "invocation_id": .string(requireWorkflowUUID(rawInvocation, label: "invocation_id")),
            "part": .string(effectivePart),
            "offset": .int(offset),
        ]
    }

    func run() throws {
        let response = try executeRequest(method: "workflow.text", params: parameters(), options: options, timeoutSeconds: 30, responseLimit: 1_024 * 1_024)
        if options.json {
            printResponse(response, json: true)
        } else if case let .object(textObj) = response.result?["text"], let text = textObj["text"]?.stringValue {
            print(text, terminator: "")
        } else {
            printResponse(response, json: true)
        }
    }
}

struct WorkflowApprovalsCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "approvals", abstract: "List pending human approval gates across workflow runs")
    @Argument(help: "Optional workflow run UUID filter") var positionalRunID: String?
    @Option(name: .customLong("run-id"), help: "Filter approvals by run UUID") var runID: String?
    @OptionGroup var options: GlobalOptions

    func parameters() throws -> [String: JSONValue] {
        if positionalRunID != nil && runID != nil && positionalRunID != runID {
            throw ValidationError("Specify either positional <run_id> or --run-id, not conflicting values.")
        }
        var params: [String: JSONValue] = [:]
        if let filter = positionalRunID ?? runID {
            params["run_id"] = try .string(requireWorkflowUUID(filter, label: "run_id"))
        }
        return params
    }

    func run() throws {
        let response = try executeRequest(method: "workflow.approvals", params: parameters(), options: options, timeoutSeconds: 30)
        printResponse(response, json: options.json, method: "workflow.approvals")
    }
}

struct WorkflowBackgroundResultCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "background-result", abstract: "Inspect an unaccepted background reply for a workflow invocation")
    @Argument(help: "Workflow run UUID") var runID: String
    @Argument(help: "Optional invocation UUID (resolved automatically when unique)") var positionalInvocationID: String?
    @Option(name: .long, help: "Optional invocation UUID (alias for positional invocation_id)") var invocation: String?
    @Option(name: .long, help: "UTF-8 byte offset") var offset = 0
    @OptionGroup var options: GlobalOptions

    func parameters() throws -> [String: JSONValue] {
        guard offset >= 0 else { throw ValidationError("--offset must be nonnegative.") }
        if let positionalInvocationID, let invocation, positionalInvocationID != invocation {
            throw ValidationError("Specify either positional <invocation_id> or --invocation, not conflicting values.")
        }
        var params: [String: JSONValue] = try [
            "run_id": .string(requireWorkflowUUID(runID, label: "run_id")),
            "offset": .int(offset),
        ]
        if let rawInvocation = invocation ?? positionalInvocationID, !rawInvocation.isEmpty {
            params["invocation_id"] = try .string(requireWorkflowUUID(rawInvocation, label: "invocation_id"))
        }
        return params
    }

    func run() throws {
        let response = try executeRequest(method: "workflow.background_result", params: parameters(), options: options, timeoutSeconds: 30, responseLimit: 1_024 * 1_024)
        printResponse(response, json: options.json)
    }
}

struct WorkflowValidateCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "validate", abstract: "Validate a workflow definition JSON file without saving")
    @Option(name: .long, help: "Local JSON definition file") var file: String
    @OptionGroup var options: GlobalOptions

    func run() throws {
        let definition = try readWorkflowDefinitionJSON(file)
        let response = try executeRequest(method: "workflow.validate", params: ["definition": definition], options: options, timeoutSeconds: 30)
        printResponse(response, json: options.json)
    }
}

struct WorkflowSaveCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "save", abstract: "Save a workflow definition JSON file")
    @Option(name: .long, help: "Local JSON definition file") var file: String
    @Option(name: .long, help: "Expected revision for updates") var revision: Int?
    @Flag(name: .customLong("clear-working-directory"), help: "Clear an existing workflow target working directory") var clearWorkingDirectory = false
    @OptionGroup var options: GlobalOptions

    func parameters() throws -> [String: JSONValue] {
        var params: [String: JSONValue] = try ["definition": readWorkflowDefinitionJSON(file)]
        if let revision {
            guard revision >= 1 else { throw ValidationError("--revision must be >= 1.") }
            params["revision"] = .int(revision)
        }
        if clearWorkingDirectory {
            params["clear_working_directory"] = .bool(true)
        }
        return params
    }

    func run() throws {
        let response = try executeRequest(method: "workflow.save", params: parameters(), options: options, timeoutSeconds: 30)
        printResponse(response, json: options.json)
    }
}

struct WorkflowDeleteCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "delete", abstract: "Delete a saved workflow definition")
    @Argument(help: "Workflow definition UUID") var id: String
    @Option(name: .long, help: "Expected revision (>= 1)") var revision: Int
    @OptionGroup var options: GlobalOptions

    func run() throws {
        guard revision >= 1 else { throw ValidationError("--revision must be >= 1.") }
        let uuid = try requireWorkflowUUID(id, label: "id")
        let response = try executeRequest(method: "workflow.delete", params: ["id": .string(uuid), "revision": .int(revision)], options: options, timeoutSeconds: 30)
        printResponse(response, json: options.json)
    }
}

struct WorkflowStartCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "start", abstract: "Start a saved workflow definition")
    @Argument(help: "Workflow definition UUID") var id: String
    @Option(name: .long, help: "Expected definition revision (>= 1)") var revision: Int
    @Option(name: .customLong("request-id"), help: "Optional idempotency request UUID (auto-generated if omitted)") var requestID: String?
    @Option(name: .customLong("expires-at"), help: "ISO-8601 authorization expiry timestamp") var expiresAt: String
    @Option(name: .long, help: "Inline initial task text") var task: String?
    @Option(name: .customLong("task-file"), help: "UTF-8 file containing initial task text") var taskFile: String?
    @Option(name: .customLong("attachment"), parsing: .singleValue, help: "Uploaded attachment UUID from `workflow attachment upload` (repeatable)") var attachments: [String] = []
    @Option(name: .long, help: "JSON file mapping role UUIDs to AgentWorkflowTarget objects") var bindings: String?
    @Option(name: .customLong("launch-specs"), help: "JSON file mapping role UUIDs to AgentWorkflowAgentLaunchSpec auto-create configs") var launchSpecs: String?
    @Option(name: .customLong("room-id"), help: "Room UUID that owns this workflow run (required)") var roomID: String?
    @Flag(help: "Include a local commit step after review (built-in development presets only)") var commit = false
    @Flag(help: "Include Design test cases and Verify test cases QA stages (built-in development presets only)") var acceptance = false
    @Flag(help: "Include human approval & publication steps (built-in Release preset only)") var publish = false
    @Flag(name: .customLong("no-artifacts"), help: "Skip local Git HEAD and artifact SHA-256 verification (requires --publish on built-in Release preset)") var noArtifacts = false
    @Option(name: .customLong("max-rounds"), help: "Override maximum loop rounds for this run (looping built-in presets only, 1...2147483647)") var maxRounds: Int?
    @Flag(name: .long, help: "Enable completion notifications for this workflow run") var notify = false
    @OptionGroup var options: GlobalOptions

    func parameters() throws -> [String: JSONValue] {
        guard revision >= 1 else { throw ValidationError("--revision must be >= 1.") }
        guard ISO8601DateFormatter().date(from: expiresAt) != nil else { throw ValidationError("--expires-at must be an ISO-8601 timestamp.") }
        guard task == nil || taskFile == nil else { throw ValidationError("Specify at most one of --task or --task-file.") }
        guard !((commit || acceptance) && publish) else { throw ValidationError("Choose development options (--commit / --acceptance) or --publish, not both.") }
        guard !noArtifacts || publish else { throw ValidationError("--no-artifacts requires --publish.") }
        guard roomID != nil || requestID != nil else {
            throw ValidationError("--room-id is required when starting a new workflow run (omit it only with an existing --request-id for legacy replay).")
        }
        let attachmentUUIDs = try attachments.map { try requireWorkflowUUID($0, label: "--attachment") }
        var params: [String: JSONValue] = try [
            "id": .string(requireWorkflowUUID(id, label: "id")),
            "revision": .int(revision),
            "request_id": .string(requireWorkflowUUID(requestID ?? UUID().uuidString, label: "--request-id")),
            "expires_at": .string(expiresAt),
        ]
        if let roomID {
            params["room_id"] = try .string(requireWorkflowUUID(roomID, label: "--room-id"))
        }
        if commit {
            params["commit"] = .bool(true)
        }
        if acceptance {
            params["acceptance"] = .bool(true)
        }
        if publish {
            params["publish"] = .bool(true)
        }
        if noArtifacts {
            params["requires_artifacts"] = .bool(false)
        }
        if let maxRounds {
            let maxAllowed = Int(Int32.max)
            guard (1...maxAllowed).contains(maxRounds) else {
                throw ValidationError("--max-rounds must be between 1 and \(maxAllowed).")
            }
            params["max_rounds"] = .int(maxRounds)
        }
        if let taskFile {
            let data = try Data(contentsOf: URL(fileURLWithPath: localCLIPath(taskFile)))
            guard data.count <= 128 * 1_024, let text = String(data: data, encoding: .utf8) else {
                throw ValidationError("--task-file must be UTF-8 and <= 128 KiB.")
            }
            params["initial_input"] = .object([
                "text": .string(text),
                "attachmentIDs": .array(attachmentUUIDs.map(JSONValue.string)),
            ])
        } else if let task {
            params["initial_input"] = .object([
                "text": .string(task),
                "attachmentIDs": .array(attachmentUUIDs.map(JSONValue.string)),
            ])
        } else if !attachmentUUIDs.isEmpty {
            params["attachment_ids"] = .array(attachmentUUIDs.map(JSONValue.string))
        }
        if let bindings {
            let data = try Data(contentsOf: URL(fileURLWithPath: localCLIPath(bindings)))
            params["role_bindings"] = try JSONDecoder().decode(JSONValue.self, from: data)
        }
        if let launchSpecs {
            let data = try Data(contentsOf: URL(fileURLWithPath: localCLIPath(launchSpecs)))
            params["role_launch_specs"] = try JSONDecoder().decode(JSONValue.self, from: data)
        }
        if notify {
            params["notify"] = .bool(true)
        }
        return params
    }

    func run() throws {
        let response = try executeRequest(method: "workflow.start", params: parameters(), options: options, timeoutSeconds: 60)
        printResponse(response, json: options.json)
    }
}

struct WorkflowPauseCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "pause", abstract: "Pause an active workflow run")
    @Argument(help: "Workflow run UUID") var id: String
    @Option(name: .long, help: "Expected run revision (>= 1)") var revision: Int
    @OptionGroup var options: GlobalOptions

    func run() throws {
        guard revision >= 1 else { throw ValidationError("--revision must be >= 1.") }
        let uuid = try requireWorkflowUUID(id, label: "id")
        let response = try executeRequest(method: "workflow.pause", params: ["id": .string(uuid), "revision": .int(revision)], options: options, timeoutSeconds: 30)
        printResponse(response, json: options.json)
    }
}

struct WorkflowResumeCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "resume", abstract: "Resume a paused workflow run (optionally renewing authorization)")
    @Argument(help: "Workflow run UUID") var id: String
    @Option(name: .long, help: "Expected run revision (>= 1)") var revision: Int
    @Option(name: .customLong("round-limit"), help: "Optional updated loop round limit") var roundLimit: Int?
    @Option(name: .customLong("expires-at"), help: "Optional renewed ISO-8601 expiry timestamp") var expiresAt: String?
    @OptionGroup var options: GlobalOptions

    func run() throws {
        guard revision >= 1 else { throw ValidationError("--revision must be >= 1.") }
        var params: [String: JSONValue] = try ["id": .string(requireWorkflowUUID(id, label: "id")), "revision": .int(revision)]
        if let roundLimit {
            params["round_limit"] = .int(roundLimit)
        }
        if let expiresAt {
            guard ISO8601DateFormatter().date(from: expiresAt) != nil else { throw ValidationError("--expires-at must be an ISO-8601 timestamp.") }
            params["expires_at"] = .string(expiresAt)
        }
        let response = try executeRequest(method: "workflow.resume", params: params, options: options, timeoutSeconds: 30)
        printResponse(response, json: options.json)
    }
}

struct WorkflowRenewCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "renew", abstract: "Renew authorization expiry and resume a workflow run")
    @Argument(help: "Workflow run UUID") var id: String
    @Option(name: .long, help: "Expected run revision (>= 1)") var revision: Int
    @Option(name: .customLong("expires-at"), help: "New ISO-8601 authorization expiry timestamp") var expiresAt: String
    @Option(name: .customLong("round-limit"), help: "Optional updated loop round limit") var roundLimit: Int?
    @OptionGroup var options: GlobalOptions

    func run() throws {
        guard revision >= 1 else { throw ValidationError("--revision must be >= 1.") }
        guard ISO8601DateFormatter().date(from: expiresAt) != nil else { throw ValidationError("--expires-at must be an ISO-8601 timestamp.") }
        var params: [String: JSONValue] = try [
            "id": .string(requireWorkflowUUID(id, label: "id")),
            "revision": .int(revision),
            "expires_at": .string(expiresAt),
        ]
        if let roundLimit {
            params["round_limit"] = .int(roundLimit)
        }
        let response = try executeRequest(method: "workflow.renew", params: params, options: options, timeoutSeconds: 30)
        printResponse(response, json: options.json)
    }
}

struct WorkflowRemindCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "remind", abstract: "Remind an Agent awaiting step completion")
    @Argument(help: "Workflow run UUID") var runID: String
    @Argument(help: "Optional invocation UUID (resolved automatically when unique)") var positionalInvocationID: String?
    @Option(name: .long, help: "Optional invocation UUID (alias for positional invocation_id)") var invocation: String?
    @Option(name: .long, help: "Expected run revision (>= 1)") var revision: Int
    @OptionGroup var options: GlobalOptions

    func parameters() throws -> [String: JSONValue] {
        guard revision >= 1 else { throw ValidationError("--revision must be >= 1.") }
        if let positionalInvocationID, let invocation, positionalInvocationID != invocation {
            throw ValidationError("Specify either positional <invocation_id> or --invocation, not conflicting values.")
        }
        var params: [String: JSONValue] = try [
            "run_id": .string(requireWorkflowUUID(runID, label: "run_id")),
            "revision": .int(revision),
        ]
        if let rawInvocation = invocation ?? positionalInvocationID, !rawInvocation.isEmpty {
            params["invocation_id"] = try .string(requireWorkflowUUID(rawInvocation, label: "invocation_id"))
        }
        return params
    }

    func run() throws {
        let response = try executeRequest(method: "workflow.remind", params: parameters(), options: options, timeoutSeconds: 30)
        printResponse(response, json: options.json)
    }
}

struct WorkflowEndCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "end", abstract: "End a workflow run")
    @Argument(help: "Workflow run UUID") var id: String
    @Option(name: .long, help: "Expected run revision (>= 1)") var revision: Int
    @OptionGroup var options: GlobalOptions

    func run() throws {
        guard revision >= 1 else { throw ValidationError("--revision must be >= 1.") }
        let uuid = try requireWorkflowUUID(id, label: "id")
        let response = try executeRequest(method: "workflow.end", params: ["id": .string(uuid), "revision": .int(revision)], options: options, timeoutSeconds: 30)
        printResponse(response, json: options.json)
    }
}

struct WorkflowDeleteRunCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "delete-run", abstract: "Delete a finished or ended workflow run")
    @Argument(help: "Workflow run UUID") var id: String
    @Option(name: .long, help: "Optional expected run revision (>= 1; Host resolves terminal run revision when omitted)") var revision: Int?
    @OptionGroup var options: GlobalOptions

    func parameters() throws -> [String: JSONValue] {
        var params: [String: JSONValue] = try ["id": .string(requireWorkflowUUID(id, label: "id"))]
        if let revision {
            guard revision >= 1 else { throw ValidationError("--revision must be >= 1.") }
            params["revision"] = .int(revision)
        }
        return params
    }

    func run() throws {
        let response = try executeRequest(method: "workflow.delete_run", params: parameters(), options: options, timeoutSeconds: 30)
        printResponse(response, json: options.json)
    }
}

struct WorkflowAcceptBackgroundCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "accept-background", abstract: "Accept a verified background reply after reviewing its SHA-256")
    @Argument(help: "Workflow run UUID") var runID: String
    @Argument(help: "Optional invocation UUID (resolved automatically when unique)") var positionalInvocationID: String?
    @Option(name: .long, help: "Optional invocation UUID (alias for positional invocation_id)") var invocation: String?
    @Option(name: .long, help: "Expected run revision (>= 1)") var revision: Int
    @Option(name: .long, help: "Expected SHA-256 digest from `workflow background-result`") var sha256: String
    @Option(name: .customLong("turn-id"), help: "Expected native turn ID from `workflow background-result`") var turnID: String?
    @Flag(name: .customLong("confirm-live-process"), help: "Confirm adopting the saved reply while the original Agent process is still running (idle)") var confirmLiveProcess = false
    @Flag(name: .customLong("confirm-later-conversation"), help: "Confirm adopting the saved reply even though later conversation turns exist") var confirmLaterConversation = false
    @Flag(name: .customLong("confirm-unrequested-completion"), help: "Confirm force-completing an explicit step that has not called complete-step") var confirmUnrequestedCompletion = false
    @OptionGroup var options: GlobalOptions

    func parameters() throws -> [String: JSONValue] {
        guard revision >= 1 else { throw ValidationError("--revision must be >= 1.") }
        guard !sha256.isEmpty else { throw ValidationError("--sha256 is required.") }
        if let positionalInvocationID, let invocation, positionalInvocationID != invocation {
            throw ValidationError("Specify either positional <invocation_id> or --invocation, not conflicting values.")
        }
        var params: [String: JSONValue] = try [
            "run_id": .string(requireWorkflowUUID(runID, label: "run_id")),
            "revision": .int(revision),
            "sha256": .string(sha256),
        ]
        if let rawInvocation = invocation ?? positionalInvocationID, !rawInvocation.isEmpty {
            params["invocation_id"] = try .string(requireWorkflowUUID(rawInvocation, label: "invocation_id"))
        }
        if let turnID, turnID.isEmpty {
            throw ValidationError("--turn-id must not be empty.")
        }
        let hasNewConfirmation = (turnID != nil)
            || confirmLiveProcess
            || confirmLaterConversation
            || confirmUnrequestedCompletion
        if hasNewConfirmation {
            if let turnID, !turnID.isEmpty {
                params["expected_turn_id"] = .string(turnID)
            }
            params["confirmed_live_process"] = .bool(confirmLiveProcess)
            params["confirmed_later_conversation"] = .bool(confirmLaterConversation)
            params["confirmed_unrequested_completion"] = .bool(confirmUnrequestedCompletion)
        }
        return params
    }

    func run() throws {
        let response = try executeRequest(method: "workflow.accept_background", params: parameters(), options: options, timeoutSeconds: 30)
        printResponse(response, json: options.json)
    }
}

struct WorkflowApproveCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "approve",
        abstract: "Approve a pending workflow human gate (Tier 3B human-confirmed)"
    )
    @Argument(help: "Workflow run UUID") var runID: String
    @Argument(help: "Invocation/approval UUID (or pass --approval-id)") var positionalInvocationID: String?
    @Option(name: .customLong("approval-id"), help: "Pending approval/invocation UUID") var approvalID: String?
    @Option(name: .long, help: "Expected run revision (optional; Host binds current revision before prompting)") var revision: Int?
    @Option(name: .long, help: "Optional operator audit note") var note: String?
    @OptionGroup var options: GlobalOptions

    func parameters() throws -> [String: JSONValue] {
        if let revision, revision < 1 {
            throw ValidationError("--revision must be >= 1.")
        }
        if positionalInvocationID != nil && approvalID != nil && positionalInvocationID != approvalID {
            throw ValidationError("Specify either positional <invocation_id> or --approval-id, not conflicting values.")
        }
        guard let targetID = approvalID ?? positionalInvocationID else {
            throw ValidationError("Provide --approval-id <uuid> (or positional <invocation_id>).")
        }
        var params: [String: JSONValue] = try [
            "run_id": .string(requireWorkflowUUID(runID, label: "run_id")),
            "invocation_id": .string(requireWorkflowUUID(targetID, label: "approval_id")),
            "approve": .bool(true),
        ]
        if let revision {
            params["revision"] = .int(revision)
        }
        if let note, !note.isEmpty {
            params["note"] = .string(note)
        }
        return params
    }

    func run() throws {
        let response = try executeRequest(method: "workflow.decide_approval", params: parameters(), options: options, timeoutSeconds: 150)
        printResponse(response, json: options.json)
    }
}

struct WorkflowRejectCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "reject",
        abstract: "Reject a pending workflow human gate (Tier 3B human-confirmed)"
    )
    @Argument(help: "Workflow run UUID") var runID: String
    @Argument(help: "Invocation/approval UUID (or pass --approval-id)") var positionalInvocationID: String?
    @Option(name: .customLong("approval-id"), help: "Pending approval/invocation UUID") var approvalID: String?
    @Option(name: .long, help: "Expected run revision (optional; Host binds current revision before prompting)") var revision: Int?
    @Option(name: .long, help: "Optional operator audit note") var note: String?
    @OptionGroup var options: GlobalOptions

    func parameters() throws -> [String: JSONValue] {
        if let revision, revision < 1 {
            throw ValidationError("--revision must be >= 1.")
        }
        if positionalInvocationID != nil && approvalID != nil && positionalInvocationID != approvalID {
            throw ValidationError("Specify either positional <invocation_id> or --approval-id, not conflicting values.")
        }
        guard let targetID = approvalID ?? positionalInvocationID else {
            throw ValidationError("Provide --approval-id <uuid> (or positional <invocation_id>).")
        }
        var params: [String: JSONValue] = try [
            "run_id": .string(requireWorkflowUUID(runID, label: "run_id")),
            "invocation_id": .string(requireWorkflowUUID(targetID, label: "approval_id")),
            "approve": .bool(false),
        ]
        if let revision {
            params["revision"] = .int(revision)
        }
        if let note, !note.isEmpty {
            params["note"] = .string(note)
        }
        return params
    }

    func run() throws {
        let response = try executeRequest(method: "workflow.decide_approval", params: parameters(), options: options, timeoutSeconds: 150)
        printResponse(response, json: options.json)
    }
}

struct WorkflowAttachmentCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "attachment",
        abstract: "Upload or discard workflow input attachments",
        subcommands: [WorkflowAttachmentUploadCommand.self, WorkflowAttachmentDiscardCommand.self]
    )
}

struct WorkflowAttachmentUploadCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "upload", abstract: "Upload a local file as a workflow attachment")
    @Argument(help: "Local file path") var path: String
    @Option(name: .long, help: "Optional attachment filename") var name: String?
    @Option(name: .customLong("media-type"), help: "Optional MIME type (e.g. image/png, text/plain)") var mediaType: String?
    @OptionGroup var options: GlobalOptions

    func run() throws {
        var params: [String: JSONValue] = ["path": .string(localCLIPath(path))]
        if let name, !name.isEmpty {
            params["name"] = .string(name)
        }
        if let mediaType, !mediaType.isEmpty {
            params["media_type"] = .string(mediaType)
        }
        let response = try executeRequest(method: "workflow.attachment.upload", params: params, options: options, timeoutSeconds: 120)
        printResponse(response, json: options.json)
    }
}

struct WorkflowAttachmentDiscardCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "discard", abstract: "Discard an uploaded workflow attachment by UUID")
    @Argument(help: "Attachment UUID") var id: String
    @OptionGroup var options: GlobalOptions

    func run() throws {
        let uuid = try requireWorkflowUUID(id, label: "id")
        let response = try executeRequest(method: "workflow.attachment.discard", params: ["id": .string(uuid)], options: options, timeoutSeconds: 30)
        printResponse(response, json: options.json)
    }
}
