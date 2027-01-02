import ArgumentParser
import Foundation

// MARK: - Top-Level `schedule` and Alias `timer`

struct ScheduleCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "schedule",
        abstract: "Manage persistent Agent message and Workflow schedules (timers)",
        subcommands: scheduleSubcommands
    )
}

struct TimerCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "timer",
        abstract: "Alias for `ctrlx schedule`",
        subcommands: scheduleSubcommands
    )
}

private let scheduleSubcommands: [ParsableCommand.Type] = [
    ScheduleListCommand.self,
    ScheduleShowCommand.self,
    ScheduleHistoryCommand.self,
    ScheduleCreateMessageCommand.self,
    ScheduleCreateWorkflowCommand.self,
    ScheduleUpdateCommand.self,
    ScheduleEnableCommand.self,
    ScheduleDisableCommand.self,
    ScheduleDeleteCommand.self,
    ScheduleRunNowCommand.self,
]

// MARK: - Orbie `orbie schedules`

struct OrbieSchedulesCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "schedules",
        abstract: "Manage Host schedules from the verified Orbie conversation",
        subcommands: [
            OrbieSchedulesListCommand.self,
            OrbieSchedulesShowCommand.self,
            OrbieSchedulesHistoryCommand.self,
            OrbieSchedulesCreateMessageCommand.self,
            OrbieSchedulesCreateWorkflowCommand.self,
            OrbieSchedulesUpdateCommand.self,
            OrbieSchedulesEnableCommand.self,
            OrbieSchedulesDisableCommand.self,
            OrbieSchedulesDeleteCommand.self,
            OrbieSchedulesRunNowCommand.self,
        ]
    )
}

// MARK: - Shared Option Groups & Validation

struct ScheduleTriggerOptions: ParsableArguments {
    @Option(name: .long, help: "One-shot ISO-8601 timestamp (e.g. 2027-01-04T09:05:00+08:00)")
    var at: String?

    @Option(name: .customLong("in"), help: "One-shot relative delay (e.g. 30s, 5m, 2h, 1d)")
    var inDelay: String?

    @Option(name: .long, help: "Repeating fixed interval (minimum 1m, e.g. 15m, 2h)")
    var every: String?

    @Option(name: .long, help: "Daily Host wall-clock time in 24-hour HH:MM (e.g. 09:30)")
    var daily: String?

    @Option(name: .long, help: "Weekly schedule '<weekdays>@HH:MM' (e.g. mon,fri@09:30)")
    var weekly: String?

    @Option(name: .long, help: "Strict numeric 5-field cron expression (e.g. '*/15 9-10 * * 1,3')")
    var cron: String?

    func appendParameters(into params: inout [String: JSONValue], required: Bool) throws {
        let provided: [(String, String?)] = [
            ("at", at),
            ("in", inDelay),
            ("every", every),
            ("daily", daily),
            ("weekly", weekly),
            ("cron", cron),
        ].filter { $0.1 != nil }

        if provided.isEmpty {
            if required {
                throw ValidationError("Specify exactly one trigger: --at, --in, --every, --daily, --weekly, or --cron.")
            }
            return
        }
        guard provided.count == 1, let (key, raw) = provided.first, let value = raw else {
            throw ValidationError("Trigger flags (--at, --in, --every, --daily, --weekly, --cron) are mutually exclusive.")
        }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw ValidationError("--\(key) cannot be empty.")
        }
        params[key] = .string(trimmed)
    }
}

struct SchedulePolicyOptions: ParsableArguments {
    @Option(name: .customLong("busy-policy"), help: "Behavior when target is busy or offline: 'skip' (default) or 'defer'")
    var busyPolicy: String?

    @Option(name: .customLong("max-delay-minutes"), help: "Maximum defer retry window in minutes (1–1440; requires --busy-policy defer)")
    var maxDelayMinutes: Int?

    @Flag(name: .customLong("notify-on-completion"), help: "Also send a notification when execution succeeds")
    var notifyOnCompletion = false

    @Flag(name: .customLong("no-notify-on-failure"), help: "Disable failure/skip/missed/uncertain notifications")
    var noNotifyOnFailure = false

    @Flag(name: .customLong("disabled"), help: "Create the schedule in a disabled state")
    var disabled = false

    func appendCreateParameters(into params: inout [String: JSONValue]) throws {
        if let busyPolicy {
            let normalized = busyPolicy.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard ["skip", "defer", "defer_retry"].contains(normalized) else {
                throw ValidationError("--busy-policy must be 'skip' or 'defer'.")
            }
            params["busy_policy"] = .string(normalized == "defer_retry" ? "defer" : normalized)
        }
        if let maxDelayMinutes {
            guard (1...1_440).contains(maxDelayMinutes) else {
                throw ValidationError("--max-delay-minutes must be between 1 and 1440.")
            }
            params["max_delay_minutes"] = .int(maxDelayMinutes)
        }
        if notifyOnCompletion {
            params["notify_on_completion"] = .bool(true)
        }
        if noNotifyOnFailure {
            params["notify_on_failure"] = .bool(false)
        }
        if disabled {
            params["enabled"] = .bool(false)
        }
    }
}

private func requireScheduleUUID(_ raw: String, label: String) throws -> String {
    guard let id = UUID(uuidString: raw.trimmingCharacters(in: .whitespacesAndNewlines)) else {
        throw ValidationError("\(label) must be a valid UUID.")
    }
    return id.uuidString
}

private func parseScheduleJSONObject(_ raw: String, flag: String) throws -> JSONValue {
    let data = Data(raw.utf8)
    let decoded: JSONValue
    do {
        decoded = try JSONDecoder().decode(JSONValue.self, from: data)
    } catch {
        throw ValidationError("\(flag) must be valid JSON: \(error.localizedDescription)")
    }
    guard case .object = decoded else {
        throw ValidationError("\(flag) must be a JSON object.")
    }
    return decoded
}

private func printScheduleHumanReadable(_ response: JSONRPCResponse, method: String) {
    if let error = response.error {
        printResponse(response, json: false)
        _ = error
        return
    }
    guard let result = response.result else {
        print("OK")
        return
    }
    let tz = result["hostTimeZoneID"]?.stringValue ?? ""
    switch method {
    case "schedule.list", "orbie.schedules.list":
        let items = result["schedules"]?.arrayValue ?? []
        if items.isEmpty {
            print("No schedules configured\(tz.isEmpty ? "" : " (Host timezone: \(tz))").")
            return
        }
        if !tz.isEmpty {
            print("Host timezone: \(tz)")
        }
        for raw in items {
            let item = raw.objectValue ?? [:]
            let id = item["id"]?.stringValue ?? "?"
            let rev = item["revision"]?.intValue.map { "r\($0)" } ?? ""
            let name = item["name"]?.stringValue ?? "(unnamed)"
            let enabled = item["enabled"]?.boolValue == true
            let needsReconfirm = item["needsReconfirmation"]?.boolValue == true
            let status = needsReconfirm ? "PAUSED(reconfirm)" : (enabled ? "ENABLED" : "DISABLED")
            let kind = item["actionKindTitle"]?.stringValue ?? ""
            let target = item["targetTitle"]?.stringValue ?? ""
            let next = item["nextRunAt"]?.stringValue ?? "none"
            print("\(id) [\(rev)] \(status) | \(name) | \(kind): \(target) | next: \(next)")
        }

    case "schedule.history", "orbie.schedules.history":
        let items = result["history"]?.arrayValue ?? []
        if items.isEmpty {
            print("No execution history yet.")
            return
        }
        for raw in items {
            let item = raw.objectValue ?? [:]
            let fireID = item["fireID"]?.stringValue ?? "?"
            let kind = item["triggerKind"]?.stringValue ?? "?"
            let outcome = item["outcome"]?.stringValue ?? "?"
            let finished = item["finishedAt"]?.stringValue ?? "?"
            let detail = item["detail"]?.stringValue ?? ""
            print("\(finished) [\(kind)] \(outcome.uppercased()) fire=\(fireID)\(detail.isEmpty ? "" : " — \(detail)")")
        }

    default:
        if let schedule = result["schedule"]?.objectValue {
            let id = schedule["id"]?.stringValue ?? "?"
            let rev = schedule["revision"]?.intValue ?? 0
            let name = schedule["name"]?.stringValue ?? "(unnamed)"
            let enabled = schedule["enabled"]?.boolValue == true
            let needsReconfirm = schedule["needsReconfirmation"]?.boolValue == true
            let next = schedule["nextRunAt"]?.stringValue ?? "none"
            let tzID = schedule["timeZoneID"]?.stringValue ?? tz
            print("\(name) (\(id), revision \(rev))")
            print("  Status: \(needsReconfirm ? "Paused (re-confirmation required)" : (enabled ? "Enabled" : "Disabled"))")
            if let paused = schedule["pausedReason"]?.stringValue, !paused.isEmpty {
                print("  Paused reason: \(paused)")
            }
            print("  Next run: \(next)\(tzID.isEmpty ? "" : " (\(tzID))")")
            if let activeRun = schedule["activeRunID"]?.stringValue {
                print("  Active workflow run: \(activeRun)")
            }
            if let record = result["runRecord"]?.objectValue {
                let outcome = record["outcome"]?.stringValue ?? "?"
                let fireID = record["fireID"]?.stringValue ?? "?"
                let detail = record["detail"]?.stringValue ?? ""
                print("  Run now: \(outcome.uppercased()) (fire=\(fireID))\(detail.isEmpty ? "" : " — \(detail)")")
            }
        } else {
            printResponse(response, json: false)
        }
    }
}

private func executeScheduleCLI(
    method: String,
    params: [String: JSONValue],
    options: GlobalOptions
) throws {
    let response = try executeRequest(
        method: method,
        params: params,
        options: options,
        timeoutSeconds: 30,
        responseLimit: 512 * 1_024
    )
    if options.json {
        printResponse(response, json: true)
    } else if response.error != nil {
        printResponse(response, json: false)
    } else {
        printScheduleHumanReadable(response, method: method)
    }
}

// MARK: - General / Operator / Self-Agent Commands

struct ScheduleListCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "list", abstract: "List schedules on the target Host")
    @OptionGroup var options: GlobalOptions

    func parameters() -> [String: JSONValue] { [:] }

    func run() throws {
        try executeScheduleCLI(method: "schedule.list", params: parameters(), options: options)
    }
}

struct ScheduleShowCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "show", abstract: "Show full details of a schedule")
    @Argument(help: "Schedule UUID") var id: String
    @OptionGroup var options: GlobalOptions

    func parameters() throws -> [String: JSONValue] {
        try ["id": .string(requireScheduleUUID(id, label: "id"))]
    }

    func run() throws {
        try executeScheduleCLI(method: "schedule.show", params: parameters(), options: options)
    }
}

struct ScheduleHistoryCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "history", abstract: "Show the recent 20 execution records for a schedule")
    @Argument(help: "Schedule UUID") var id: String
    @OptionGroup var options: GlobalOptions

    func parameters() throws -> [String: JSONValue] {
        try ["id": .string(requireScheduleUUID(id, label: "id"))]
    }

    func run() throws {
        try executeScheduleCLI(method: "schedule.history", params: parameters(), options: options)
    }
}

struct ScheduleCreateMessageCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "create-message",
        abstract: "Create a schedule that sends a tracked plain-text message to an Agent"
    )
    @Option(name: .long, help: "Human-readable schedule name") var name: String
    @Option(name: [.customLong("agent"), .customLong("agent-id")], help: "Target Agent ID (<hostUUID>/<paneUUID>). Optional for self-managed Agents.") var agentID: String?
    @Option(name: .long, help: "Plain-text message body (max 32,000 UTF-8 bytes)") var text: String
    @OptionGroup var trigger: ScheduleTriggerOptions
    @OptionGroup var policy: SchedulePolicyOptions
    @OptionGroup var options: GlobalOptions

    func parameters() throws -> [String: JSONValue] {
        var params: [String: JSONValue] = [
            "name": .string(name),
            "action_type": .string("message"),
            "text": .string(text),
        ]
        if let agentID {
            params["agent_id"] = .string(agentID)
        }
        try trigger.appendParameters(into: &params, required: true)
        try policy.appendCreateParameters(into: &params)
        return params
    }

    func run() throws {
        try executeScheduleCLI(method: "schedule.create", params: parameters(), options: options)
    }
}

struct ScheduleCreateWorkflowCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "create-workflow",
        abstract: "Create a schedule that starts a built-in or custom Workflow"
    )
    @Option(name: .long, help: "Human-readable schedule name") var name: String
    @Option(name: [.customLong("workflow"), .customLong("definition-id")], help: "Workflow definition UUID (built-in preset or custom)") var definitionID: String
    @Option(name: .customLong("room-id"), help: "Target Room UUID") var roomID: String
    @Option(name: [.customLong("input"), .customLong("initial-input")], help: "Optional plain-text initial task input") var initialInput: String?
    @Flag(help: "Enable local commit step (built-in development presets)") var commit = false
    @Flag(help: "Enable acceptance testing (built-in development presets)") var acceptance = false
    @Flag(help: "Enable publish step (built-in Release preset)") var publish = false
    @Flag(name: .customLong("no-artifacts"), help: "Disable artifact verification (requires --publish)") var noArtifacts = false
    @Option(name: .customLong("max-rounds"), help: "Maximum loop rounds for built-in presets") var maxRounds: Int?
    @Option(name: .customLong("role-bindings-json"), help: "JSON object mapping role UUID -> AgentWorkflowTarget {\"hostID\",\"windowID\",\"paneID\"}") var roleBindingsJSON: String?
    @Option(name: .customLong("role-launch-specs-json"), help: "JSON object mapping role UUID -> AgentWorkflowAgentLaunchSpec auto-create config") var roleLaunchSpecsJSON: String?
    @Option(name: .customLong("auth-duration-seconds"), help: "Per-run authorization duration in seconds (default 3600)") var authDurationSeconds: Int?
    @Flag(name: .customLong("notify-on-agent-completion"), help: "Notify when individual workflow Agents complete") var notifyOnAgentCompletion = false
    @Flag(name: .customLong("allow-directory-mismatch"), help: "Allow starting when bound Agents are in different folders") var allowDirectoryMismatch = false
    @OptionGroup var trigger: ScheduleTriggerOptions
    @OptionGroup var policy: SchedulePolicyOptions
    @OptionGroup var options: GlobalOptions

    func parameters() throws -> [String: JSONValue] {
        var params: [String: JSONValue] = try [
            "name": .string(name),
            "action_type": .string("workflow"),
            "definition_id": .string(requireScheduleUUID(definitionID, label: "--workflow")),
            "room_id": .string(requireScheduleUUID(roomID, label: "--room-id")),
        ]
        if let initialInput {
            params["initial_input"] = .string(initialInput)
        }
        if commit { params["commit"] = .bool(true) }
        if acceptance { params["acceptance"] = .bool(true) }
        if publish { params["publish"] = .bool(true) }
        if noArtifacts { params["requires_artifacts"] = .bool(false) }
        if let maxRounds { params["max_rounds"] = .int(maxRounds) }
        if let roleBindingsJSON {
            params["role_bindings"] = try parseScheduleJSONObject(roleBindingsJSON, flag: "--role-bindings-json")
        }
        if let roleLaunchSpecsJSON {
            params["role_launch_specs"] = try parseScheduleJSONObject(roleLaunchSpecsJSON, flag: "--role-launch-specs-json")
        }
        if let authDurationSeconds {
            params["authorization_duration_seconds"] = .int(authDurationSeconds)
        }
        if notifyOnAgentCompletion {
            params["notify_on_agent_completion"] = .bool(true)
        }
        if allowDirectoryMismatch {
            params["allow_directory_mismatch"] = .bool(true)
        }
        try trigger.appendParameters(into: &params, required: true)
        try policy.appendCreateParameters(into: &params)
        return params
    }

    func run() throws {
        try executeScheduleCLI(method: "schedule.create", params: parameters(), options: options)
    }
}

struct ScheduleUpdateCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "update", abstract: "Update an existing schedule using optimistic concurrency (--revision)")
    @Argument(help: "Schedule UUID") var id: String
    @Option(name: .long, help: "Expected current revision of the schedule") var revision: Int
    @Option(name: .long, help: "Updated schedule name") var name: String?
    @Option(name: .customLong("action-type"), help: "Optional action type change: 'message' or 'workflow'") var actionType: String?
    @Option(name: [.customLong("agent"), .customLong("agent-id")], help: "Updated target Agent ID") var agentID: String?
    @Option(name: .long, help: "Updated plain-text message body") var text: String?
    @Option(name: [.customLong("workflow"), .customLong("definition-id")], help: "Updated Workflow definition UUID") var definitionID: String?
    @Option(name: .customLong("room-id"), help: "Updated Room UUID") var roomID: String?
    @Option(name: [.customLong("input"), .customLong("initial-input")], help: "Updated plain-text Workflow initial input") var initialInput: String?
    @Option(name: .customLong("role-bindings-json"), help: "Updated JSON object mapping role UUID -> AgentWorkflowTarget {\"hostID\",\"windowID\",\"paneID\"}") var roleBindingsJSON: String?
    @Option(name: .customLong("role-launch-specs-json"), help: "Updated JSON object mapping role UUID -> AgentWorkflowAgentLaunchSpec auto-create config") var roleLaunchSpecsJSON: String?
    @Option(name: .customLong("busy-policy"), help: "Updated busy policy: 'skip' or 'defer'") var busyPolicy: String?
    @Option(name: .customLong("max-delay-minutes"), help: "Updated max defer delay in minutes") var maxDelayMinutes: Int?
    @Option(name: .customLong("notify-on-completion"), help: "true or false") var notifyOnCompletion: Bool?
    @Option(name: .customLong("notify-on-failure"), help: "true or false") var notifyOnFailure: Bool?
    @Option(name: .customLong("enabled"), help: "true or false") var enabled: Bool?
    @OptionGroup var trigger: ScheduleTriggerOptions
    @OptionGroup var options: GlobalOptions

    func parameters() throws -> [String: JSONValue] {
        guard revision >= 1 else { throw ValidationError("--revision must be >= 1.") }
        var params: [String: JSONValue] = try [
            "id": .string(requireScheduleUUID(id, label: "id")),
            "revision": .int(revision),
        ]
        if let name { params["name"] = .string(name) }
        if let actionType { params["action_type"] = .string(actionType) }
        if let agentID { params["agent_id"] = .string(agentID) }
        if let text { params["text"] = .string(text) }
        if let definitionID { params["definition_id"] = try .string(requireScheduleUUID(definitionID, label: "--workflow")) }
        if let roomID { params["room_id"] = try .string(requireScheduleUUID(roomID, label: "--room-id")) }
        if let initialInput { params["initial_input"] = .string(initialInput) }
        if let roleBindingsJSON { params["role_bindings"] = try parseScheduleJSONObject(roleBindingsJSON, flag: "--role-bindings-json") }
        if let roleLaunchSpecsJSON { params["role_launch_specs"] = try parseScheduleJSONObject(roleLaunchSpecsJSON, flag: "--role-launch-specs-json") }
        if let busyPolicy { params["busy_policy"] = .string(busyPolicy) }
        if let maxDelayMinutes { params["max_delay_minutes"] = .int(maxDelayMinutes) }
        if let notifyOnCompletion { params["notify_on_completion"] = .bool(notifyOnCompletion) }
        if let notifyOnFailure { params["notify_on_failure"] = .bool(notifyOnFailure) }
        if let enabled { params["enabled"] = .bool(enabled) }
        try trigger.appendParameters(into: &params, required: false)
        return params
    }

    func run() throws {
        try executeScheduleCLI(method: "schedule.update", params: parameters(), options: options)
    }
}

struct ScheduleEnableCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "enable", abstract: "Enable a disabled or paused schedule")
    @Argument(help: "Schedule UUID") var id: String
    @Option(name: .long, help: "Expected current revision of the schedule") var revision: Int
    @Flag(name: .long, help: "Re-confirm changed target identity or Workflow configuration revision") var reconfirm = false
    @OptionGroup var options: GlobalOptions

    func parameters() throws -> [String: JSONValue] {
        guard revision >= 1 else { throw ValidationError("--revision must be >= 1.") }
        var params: [String: JSONValue] = try [
            "id": .string(requireScheduleUUID(id, label: "id")),
            "revision": .int(revision),
        ]
        if reconfirm {
            params["reconfirm"] = .bool(true)
        }
        return params
    }

    func run() throws {
        try executeScheduleCLI(method: "schedule.enable", params: parameters(), options: options)
    }
}

struct ScheduleDisableCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "disable", abstract: "Disable a schedule and cancel any pending deferred retry")
    @Argument(help: "Schedule UUID") var id: String
    @Option(name: .long, help: "Expected current revision of the schedule") var revision: Int
    @OptionGroup var options: GlobalOptions

    func parameters() throws -> [String: JSONValue] {
        guard revision >= 1 else { throw ValidationError("--revision must be >= 1.") }
        return try [
            "id": .string(requireScheduleUUID(id, label: "id")),
            "revision": .int(revision),
        ]
    }

    func run() throws {
        try executeScheduleCLI(method: "schedule.disable", params: parameters(), options: options)
    }
}

struct ScheduleDeleteCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "delete", abstract: "Delete a schedule")
    @Argument(help: "Schedule UUID") var id: String
    @Option(name: .long, help: "Expected current revision of the schedule") var revision: Int
    @OptionGroup var options: GlobalOptions

    func parameters() throws -> [String: JSONValue] {
        guard revision >= 1 else { throw ValidationError("--revision must be >= 1.") }
        return try [
            "id": .string(requireScheduleUUID(id, label: "id")),
            "revision": .int(revision),
        ]
    }

    func run() throws {
        try executeScheduleCLI(method: "schedule.delete", params: parameters(), options: options)
    }
}

struct ScheduleRunNowCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "run-now", abstract: "Trigger an enabled schedule immediately without altering its next scheduled time")
    @Argument(help: "Schedule UUID") var id: String
    @Option(name: .long, help: "Expected current revision of the schedule") var revision: Int
    @OptionGroup var options: GlobalOptions

    func parameters() throws -> [String: JSONValue] {
        guard revision >= 1 else { throw ValidationError("--revision must be >= 1.") }
        return try [
            "id": .string(requireScheduleUUID(id, label: "id")),
            "revision": .int(revision),
        ]
    }

    func run() throws {
        try executeScheduleCLI(method: "schedule.run_now", params: parameters(), options: options)
    }
}

// MARK: - Orbie Schedule Subcommands (`ctrlx orbie schedules ...`)

private func rejectOrbieScheduleTargetOverrides(_ options: GlobalOptions) throws {
    try rejectRemoteHost(options, command: "orbie schedules")
    guard options.pane == nil, options.room == nil, options.window == nil else {
        throw ValidationError("Orbie authority comes from the calling Orbie conversation; --pane/--room/--window overrides are not allowed.")
    }
}

struct OrbieSchedulesListCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "list", abstract: "List schedules on this Host")
    @OptionGroup var options: GlobalOptions

    func run() throws {
        try rejectOrbieScheduleTargetOverrides(options)
        try executeScheduleCLI(method: "orbie.schedules.list", params: [:], options: options)
    }
}

struct OrbieSchedulesShowCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "show", abstract: "Show a schedule on this Host")
    @Argument(help: "Schedule UUID") var id: String
    @OptionGroup var options: GlobalOptions

    func run() throws {
        try rejectOrbieScheduleTargetOverrides(options)
        let params: [String: JSONValue] = try ["id": .string(requireScheduleUUID(id, label: "id"))]
        try executeScheduleCLI(method: "orbie.schedules.show", params: params, options: options)
    }
}

struct OrbieSchedulesHistoryCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "history", abstract: "Show execution history for a schedule")
    @Argument(help: "Schedule UUID") var id: String
    @OptionGroup var options: GlobalOptions

    func run() throws {
        try rejectOrbieScheduleTargetOverrides(options)
        let params: [String: JSONValue] = try ["id": .string(requireScheduleUUID(id, label: "id"))]
        try executeScheduleCLI(method: "orbie.schedules.history", params: params, options: options)
    }
}

struct OrbieSchedulesCreateMessageCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "create-message", abstract: "Create a scheduled Agent message from Orbie")
    @Option(name: .long) var name: String
    @Option(name: [.customLong("agent"), .customLong("agent-id")]) var agentID: String
    @Option(name: .long) var text: String
    @OptionGroup var trigger: ScheduleTriggerOptions
    @OptionGroup var policy: SchedulePolicyOptions
    @OptionGroup var options: GlobalOptions

    func run() throws {
        try rejectOrbieScheduleTargetOverrides(options)
        var params: [String: JSONValue] = [
            "name": .string(name),
            "action_type": .string("message"),
            "agent_id": .string(agentID),
            "text": .string(text),
        ]
        try trigger.appendParameters(into: &params, required: true)
        try policy.appendCreateParameters(into: &params)
        try executeScheduleCLI(method: "orbie.schedules.create", params: params, options: options)
    }
}

struct OrbieSchedulesCreateWorkflowCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "create-workflow", abstract: "Create a scheduled Workflow from Orbie")
    @Option(name: .long) var name: String
    @Option(name: [.customLong("workflow"), .customLong("definition-id")]) var definitionID: String
    @Option(name: .customLong("room-id")) var roomID: String
    @Option(name: [.customLong("input"), .customLong("initial-input")]) var initialInput: String?
    @Flag var commit = false
    @Flag var acceptance = false
    @Flag var publish = false
    @Flag(name: .customLong("no-artifacts")) var noArtifacts = false
    @Option(name: .customLong("max-rounds")) var maxRounds: Int?
    @Option(name: .customLong("role-bindings-json"), help: "JSON object mapping role UUID -> AgentWorkflowTarget {\"hostID\",\"windowID\",\"paneID\"}") var roleBindingsJSON: String?
    @Option(name: .customLong("role-launch-specs-json"), help: "JSON object mapping role UUID -> AgentWorkflowAgentLaunchSpec auto-create config") var roleLaunchSpecsJSON: String?
    @Option(name: .customLong("auth-duration-seconds")) var authDurationSeconds: Int?
    @Flag(name: .customLong("notify-on-agent-completion")) var notifyOnAgentCompletion = false
    @Flag(name: .customLong("allow-directory-mismatch")) var allowDirectoryMismatch = false
    @OptionGroup var trigger: ScheduleTriggerOptions
    @OptionGroup var policy: SchedulePolicyOptions
    @OptionGroup var options: GlobalOptions

    func run() throws {
        try rejectOrbieScheduleTargetOverrides(options)
        var params: [String: JSONValue] = try [
            "name": .string(name),
            "action_type": .string("workflow"),
            "definition_id": .string(requireScheduleUUID(definitionID, label: "--workflow")),
            "room_id": .string(requireScheduleUUID(roomID, label: "--room-id")),
        ]
        if let initialInput { params["initial_input"] = .string(initialInput) }
        if commit { params["commit"] = .bool(true) }
        if acceptance { params["acceptance"] = .bool(true) }
        if publish { params["publish"] = .bool(true) }
        if noArtifacts { params["requires_artifacts"] = .bool(false) }
        if let maxRounds { params["max_rounds"] = .int(maxRounds) }
        if let roleBindingsJSON { params["role_bindings"] = try parseScheduleJSONObject(roleBindingsJSON, flag: "--role-bindings-json") }
        if let roleLaunchSpecsJSON { params["role_launch_specs"] = try parseScheduleJSONObject(roleLaunchSpecsJSON, flag: "--role-launch-specs-json") }
        if let authDurationSeconds { params["authorization_duration_seconds"] = .int(authDurationSeconds) }
        if notifyOnAgentCompletion { params["notify_on_agent_completion"] = .bool(true) }
        if allowDirectoryMismatch { params["allow_directory_mismatch"] = .bool(true) }
        try trigger.appendParameters(into: &params, required: true)
        try policy.appendCreateParameters(into: &params)
        try executeScheduleCLI(method: "orbie.schedules.create", params: params, options: options)
    }
}

struct OrbieSchedulesUpdateCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "update", abstract: "Update a schedule from Orbie")
    @Argument var id: String
    @Option(name: .long) var revision: Int
    @Option(name: .long) var name: String?
    @Option(name: .customLong("action-type")) var actionType: String?
    @Option(name: [.customLong("agent"), .customLong("agent-id")]) var agentID: String?
    @Option(name: .long) var text: String?
    @Option(name: [.customLong("workflow"), .customLong("definition-id")]) var definitionID: String?
    @Option(name: .customLong("room-id")) var roomID: String?
    @Option(name: [.customLong("input"), .customLong("initial-input")]) var initialInput: String?
    @Option(name: .customLong("role-bindings-json"), help: "Updated JSON object mapping role UUID -> AgentWorkflowTarget {\"hostID\",\"windowID\",\"paneID\"}") var roleBindingsJSON: String?
    @Option(name: .customLong("role-launch-specs-json"), help: "Updated JSON object mapping role UUID -> AgentWorkflowAgentLaunchSpec auto-create config") var roleLaunchSpecsJSON: String?
    @Option(name: .customLong("busy-policy")) var busyPolicy: String?
    @Option(name: .customLong("max-delay-minutes")) var maxDelayMinutes: Int?
    @Option(name: .customLong("notify-on-completion")) var notifyOnCompletion: Bool?
    @Option(name: .customLong("notify-on-failure")) var notifyOnFailure: Bool?
    @Option(name: .customLong("enabled")) var enabled: Bool?
    @OptionGroup var trigger: ScheduleTriggerOptions
    @OptionGroup var options: GlobalOptions

    func run() throws {
        try rejectOrbieScheduleTargetOverrides(options)
        guard revision >= 1 else { throw ValidationError("--revision must be >= 1.") }
        var params: [String: JSONValue] = try [
            "id": .string(requireScheduleUUID(id, label: "id")),
            "revision": .int(revision),
        ]
        if let name { params["name"] = .string(name) }
        if let actionType { params["action_type"] = .string(actionType) }
        if let agentID { params["agent_id"] = .string(agentID) }
        if let text { params["text"] = .string(text) }
        if let definitionID { params["definition_id"] = try .string(requireScheduleUUID(definitionID, label: "--workflow")) }
        if let roomID { params["room_id"] = try .string(requireScheduleUUID(roomID, label: "--room-id")) }
        if let initialInput { params["initial_input"] = .string(initialInput) }
        if let roleBindingsJSON { params["role_bindings"] = try parseScheduleJSONObject(roleBindingsJSON, flag: "--role-bindings-json") }
        if let roleLaunchSpecsJSON { params["role_launch_specs"] = try parseScheduleJSONObject(roleLaunchSpecsJSON, flag: "--role-launch-specs-json") }
        if let busyPolicy { params["busy_policy"] = .string(busyPolicy) }
        if let maxDelayMinutes { params["max_delay_minutes"] = .int(maxDelayMinutes) }
        if let notifyOnCompletion { params["notify_on_completion"] = .bool(notifyOnCompletion) }
        if let notifyOnFailure { params["notify_on_failure"] = .bool(notifyOnFailure) }
        if let enabled { params["enabled"] = .bool(enabled) }
        try trigger.appendParameters(into: &params, required: false)
        try executeScheduleCLI(method: "orbie.schedules.update", params: params, options: options)
    }
}

struct OrbieSchedulesEnableCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "enable", abstract: "Enable a schedule from Orbie")
    @Argument var id: String
    @Option(name: .long) var revision: Int
    @Flag(name: .long) var reconfirm = false
    @OptionGroup var options: GlobalOptions

    func run() throws {
        try rejectOrbieScheduleTargetOverrides(options)
        guard revision >= 1 else { throw ValidationError("--revision must be >= 1.") }
        var params: [String: JSONValue] = try ["id": .string(requireScheduleUUID(id, label: "id")), "revision": .int(revision)]
        if reconfirm { params["reconfirm"] = .bool(true) }
        try executeScheduleCLI(method: "orbie.schedules.enable", params: params, options: options)
    }
}

struct OrbieSchedulesDisableCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "disable", abstract: "Disable a schedule from Orbie")
    @Argument var id: String
    @Option(name: .long) var revision: Int
    @OptionGroup var options: GlobalOptions

    func run() throws {
        try rejectOrbieScheduleTargetOverrides(options)
        guard revision >= 1 else { throw ValidationError("--revision must be >= 1.") }
        let params: [String: JSONValue] = try ["id": .string(requireScheduleUUID(id, label: "id")), "revision": .int(revision)]
        try executeScheduleCLI(method: "orbie.schedules.disable", params: params, options: options)
    }
}

struct OrbieSchedulesDeleteCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "delete", abstract: "Delete a schedule from Orbie")
    @Argument var id: String
    @Option(name: .long) var revision: Int
    @OptionGroup var options: GlobalOptions

    func run() throws {
        try rejectOrbieScheduleTargetOverrides(options)
        guard revision >= 1 else { throw ValidationError("--revision must be >= 1.") }
        let params: [String: JSONValue] = try ["id": .string(requireScheduleUUID(id, label: "id")), "revision": .int(revision)]
        try executeScheduleCLI(method: "orbie.schedules.delete", params: params, options: options)
    }
}

struct OrbieSchedulesRunNowCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "run-now", abstract: "Trigger a schedule immediately from Orbie")
    @Argument var id: String
    @Option(name: .long) var revision: Int
    @OptionGroup var options: GlobalOptions

    func run() throws {
        try rejectOrbieScheduleTargetOverrides(options)
        guard revision >= 1 else { throw ValidationError("--revision must be >= 1.") }
        let params: [String: JSONValue] = try ["id": .string(requireScheduleUUID(id, label: "id")), "revision": .int(revision)]
        try executeScheduleCLI(method: "orbie.schedules.run_now", params: params, options: options)
    }
}
