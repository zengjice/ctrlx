import CtrlxNetworking
import Foundation

/// Shared strict-allowlist JSON-RPC parameter parser & response encoder used by
/// `AgentScheduleCLIService` (local & `--host` remote) and `OrbieManagementService`
/// (`orbie.schedules.*`) so all entrypoints share identical validation & error semantics (D4).
package enum AgentScheduleRPCCodec {
    private static let baseCreateKeys: Set<String> = [
        "name",
        "enabled",
        "at",
        "in",
        "in_seconds",
        "every",
        "every_minutes",
        "daily",
        "weekly",
        "cron",
        "action_type",
        "agent_id",
        "text",
        "definition_id",
        "room_id",
        "initial_input",
        "preset_options",
        "commit",
        "acceptance",
        "publish",
        "requires_artifacts",
        "max_rounds",
        "role_bindings",
        "role_launch_specs",
        "authorization_duration_seconds",
        "notify_on_agent_completion",
        "allow_directory_mismatch",
        "confirmed_directory_fingerprint",
        "busy_policy",
        "max_delay_minutes",
        "notify_on_completion",
        "notify_on_failure",
    ]

    private static let updateKeys: Set<String> = baseCreateKeys.union(["id", "revision"])

    private static let attachmentKeys: Set<String> = [
        "attachments",
        "attachment_ids",
        "attachmentIDs",
        "attachmentIds",
        "additional_attachment_ids",
        "additionalAttachmentIDs",
        "additionalAttachmentIds",
    ]

    private static let allowedRoleBindingKeys: Set<String> = [
        "hostID",
        "windowID",
        "paneID",
    ]

    private static let allowedLaunchSpecKeys: Set<String> = [
        "pluginID",
        "providerID",
        "modelSelection",
        "destination",
        "session",
        "workingDirectory",
        "roomName",
        "hostID",
        "mode",
        "forkSource",
        "forkModelPolicy",
        "autoRecycle",
    ]

    package static func assertUpdateAllowedKeys(_ params: [String: JSONValue]) throws {
        try assertAllowedKeys(params, allowed: updateKeys)
    }

    package static func assertAllowedKeys(_ params: [String: JSONValue], allowed: Set<String>) throws {
        let forbiddenIdentityKeys: Set<String> = [
            "owner", "owner_scope", "ownerScope",
            "pane", "pane_id", "paneId",
            "session", "session_id", "sessionId",
            "conversation", "conversation_id", "conversationId",
            "process_id", "processId", "runtime_id", "runtimeId",
            "host_id", "hostId",
        ]
        let attemptedIdentity = Set(params.keys).intersection(forbiddenIdentityKeys)
        if !attemptedIdentity.isEmpty {
            throw AgentScheduleError(
                "Caller identity, owner, pane, session, and process parameters cannot be supplied or overridden (\(attemptedIdentity.sorted().joined(separator: ", "))).",
                code: "permission_denied"
            )
        }
        let attemptedAttachments = Set(params.keys).intersection(attachmentKeys)
        if !attemptedAttachments.isEmpty {
            throw AgentScheduleError(
                "Scheduled messages and workflows support plain text only; attachments are not permitted.",
                code: "attachments_unsupported"
            )
        }
        for value in params.values {
            try assertNoNestedAttachmentKeys(in: value)
        }
        let unknown = Set(params.keys).subtracting(allowed)
        guard unknown.isEmpty else {
            throw AgentScheduleError(
                "Unsupported parameter(s): \(unknown.sorted().joined(separator: ", ")).",
                code: "invalid_params"
            )
        }
    }

    private static func assertNoNestedAttachmentKeys(in value: JSONValue) throws {
        switch value {
        case let .object(dict):
            if !Set(dict.keys).isDisjoint(with: attachmentKeys) {
                throw AgentScheduleError(
                    "Scheduled messages and workflows support plain text only; attachments are not permitted.",
                    code: "attachments_unsupported"
                )
            }
            for nested in dict.values {
                try assertNoNestedAttachmentKeys(in: nested)
            }
        case let .array(items):
            for item in items {
                try assertNoNestedAttachmentKeys(in: item)
            }
        default:
            break
        }
    }

    package static func requireUUID(_ params: [String: JSONValue], _ key: String) throws -> UUID {
        guard let raw = params[key]?.stringValue, let id = UUID(uuidString: raw) else {
            throw AgentScheduleError("Parameter '\(key)' must be a valid UUID.", code: "invalid_params")
        }
        return id
    }

    package static func requireRevision(_ params: [String: JSONValue]) throws -> Int {
        guard let rev = params["revision"]?.intValue, rev >= 1 else {
            throw AgentScheduleError("Parameter 'revision' must be a positive integer.", code: "invalid_params")
        }
        return rev
    }

    package static func parseCreateDraft(
        _ params: [String: JSONValue],
        defaultSelfAgentID: AgentID? = nil,
        now: Date = Date(),
        timeZone: TimeZone = .autoupdatingCurrent
    ) throws -> AgentScheduleDraft {
        try assertAllowedKeys(params, allowed: baseCreateKeys)

        guard let rawName = params["name"]?.stringValue else {
            throw AgentScheduleError("Parameter 'name' is required.", code: "invalid_params")
        }
        let name = try AgentScheduleWire.validateName(rawName)
        let enabled = try optionalBool(params, "enabled") ?? true
        guard let trigger = try parseOptionalTrigger(params, now: now, timeZone: timeZone) else {
            throw AgentScheduleError(
                "Specify exactly one trigger: 'at', 'in'/'in_seconds', 'every'/'every_minutes', 'daily', 'weekly', or 'cron'.",
                code: "invalid_params"
            )
        }
        let busyPolicy = try parseBusyPolicy(params, defaultPolicy: .skip)
        let notifyOnCompletion = try optionalBool(params, "notify_on_completion") ?? false
        let notifyOnFailure = try optionalBool(params, "notify_on_failure") ?? true
        let action = try parseActionDraft(params, defaultSelfAgentID: defaultSelfAgentID)

        return AgentScheduleDraft(
            name: name,
            enabled: enabled,
            trigger: trigger,
            action: action,
            busyPolicy: busyPolicy,
            notifyOnCompletion: notifyOnCompletion,
            notifyOnFailure: notifyOnFailure
        )
    }

    package static func parseUpdateDraft(
        _ params: [String: JSONValue],
        merging existing: AgentSchedule,
        defaultSelfAgentID: AgentID? = nil,
        now: Date = Date(),
        timeZone: TimeZone = .autoupdatingCurrent
    ) throws -> AgentScheduleDraft {
        try assertAllowedKeys(params, allowed: updateKeys)

        let name: String
        if let rawName = params["name"] {
            guard let stringName = rawName.stringValue else {
                throw AgentScheduleError("Parameter 'name' must be a string.", code: "invalid_params")
            }
            name = try AgentScheduleWire.validateName(stringName)
        } else {
            name = existing.name
        }

        let enabled = try optionalBool(params, "enabled") ?? existing.enabled
        let trigger = try parseOptionalTrigger(params, now: now, timeZone: timeZone) ?? existing.trigger
        let busyPolicy: AgentScheduleBusyPolicy
        if params["busy_policy"] != nil || params["max_delay_minutes"] != nil {
            busyPolicy = try parseBusyPolicy(params, defaultPolicy: existing.busyPolicy)
        } else {
            busyPolicy = existing.busyPolicy
        }
        let notifyOnCompletion = try optionalBool(params, "notify_on_completion") ?? existing.notifyOnCompletion
        let notifyOnFailure = try optionalBool(params, "notify_on_failure") ?? existing.notifyOnFailure

        let hasActionOverride = [
            "action_type", "agent_id", "text", "definition_id", "room_id", "initial_input",
            "preset_options", "commit", "acceptance", "publish", "requires_artifacts", "max_rounds",
            "role_bindings", "role_launch_specs", "authorization_duration_seconds",
            "notify_on_agent_completion", "allow_directory_mismatch", "confirmed_directory_fingerprint",
        ].contains { params[$0] != nil }

        let action: AgentScheduleActionDraft
        if hasActionOverride {
            if let rawType = params["action_type"]?.stringValue {
                action = try parseActionDraft(params, defaultSelfAgentID: defaultSelfAgentID)
                _ = rawType
            } else {
                switch existing.action {
                case let .sendAgentMessage(msg):
                    let forbiddenWorkflowKeys = ["definition_id", "room_id", "initial_input", "preset_options", "commit", "acceptance", "publish", "requires_artifacts", "max_rounds", "role_bindings", "role_launch_specs"]
                    if forbiddenWorkflowKeys.contains(where: { params[$0] != nil }) {
                        throw AgentScheduleError("Specify 'action_type: \"workflow\"' to change action type.", code: "invalid_params")
                    }
                    let agentID: AgentID
                    if let rawAgent = params["agent_id"] {
                        guard let str = rawAgent.stringValue, let parsed = AgentID(rawValue: str) else {
                            throw AgentScheduleError("Parameter 'agent_id' must be a valid Agent ID.", code: "invalid_params")
                        }
                        agentID = parsed
                    } else {
                        agentID = msg.agentID
                    }
                    let text: String
                    if let rawText = params["text"] {
                        guard let str = rawText.stringValue else {
                            throw AgentScheduleError("Parameter 'text' must be a string.", code: "invalid_params")
                        }
                        text = str
                    } else {
                        text = msg.text
                    }
                    try AgentScheduleWire.validatePlainText(text, fieldName: "Message text", allowEmpty: false)
                    action = .sendAgentMessage(agentID: agentID, text: text)

                case let .startWorkflow(wf):
                    if params["agent_id"] != nil || params["text"] != nil {
                        throw AgentScheduleError("Specify 'action_type: \"message\"' to change action type.", code: "invalid_params")
                    }
                    let definitionID = params["definition_id"] != nil ? try requireUUID(params, "definition_id") : wf.definitionID
                    let roomID = params["room_id"] != nil ? try requireUUID(params, "room_id") : wf.roomID
                    let initialInputText: String
                    if let rawInput = params["initial_input"] {
                        guard let str = rawInput.stringValue else {
                            throw AgentScheduleError("Parameter 'initial_input' must be a string.", code: "invalid_params")
                        }
                        initialInputText = str
                    } else {
                        initialInputText = wf.initialInputText
                    }
                    try AgentScheduleWire.validatePlainText(initialInputText, fieldName: "Workflow initial input", allowEmpty: true)
                    let presetOptions = try parsePresetOptions(params, fallback: wf.presetOptions)
                    let roleBindings = try parseRoleBindings(params) ?? wf.roleBindings
                    let roleLaunchSpecs = try parseRoleLaunchSpecs(params) ?? wf.roleLaunchSpecs
                    let authSeconds = try optionalInt(params, "authorization_duration_seconds") ?? wf.authorizationDurationSeconds
                    let notifyOnAgentCompletion = try optionalBool(params, "notify_on_agent_completion") ?? wf.notifyOnAgentCompletion
                    let allowDirMismatch = try optionalBool(params, "allow_directory_mismatch") ?? wf.allowDirectoryMismatch
                    let dirFingerprint = params["confirmed_directory_fingerprint"]?.stringValue ?? wf.confirmedDirectoryFingerprint
                    action = .startWorkflow(
                        definitionID: definitionID,
                        roomID: roomID,
                        initialInputText: initialInputText,
                        presetOptions: presetOptions,
                        roleBindings: roleBindings,
                        roleLaunchSpecs: roleLaunchSpecs,
                        authorizationDurationSeconds: authSeconds,
                        notifyOnAgentCompletion: notifyOnAgentCompletion,
                        allowDirectoryMismatch: allowDirMismatch,
                        confirmedDirectoryFingerprint: dirFingerprint
                    )
                }
            }
        } else {
            action = draftAction(from: existing.action)
        }

        return AgentScheduleDraft(
            name: name,
            enabled: enabled,
            trigger: trigger,
            action: action,
            busyPolicy: busyPolicy,
            notifyOnCompletion: notifyOnCompletion,
            notifyOnFailure: notifyOnFailure
        )
    }

    package static func draftAction(from action: AgentScheduleAction) -> AgentScheduleActionDraft {
        switch action {
        case let .sendAgentMessage(msg):
            return .sendAgentMessage(agentID: msg.agentID, text: msg.text)
        case let .startWorkflow(wf):
            return .startWorkflow(
                definitionID: wf.definitionID,
                roomID: wf.roomID,
                initialInputText: wf.initialInputText,
                presetOptions: wf.presetOptions,
                roleBindings: wf.roleBindings,
                roleLaunchSpecs: wf.roleLaunchSpecs,
                authorizationDurationSeconds: wf.authorizationDurationSeconds,
                notifyOnAgentCompletion: wf.notifyOnAgentCompletion,
                allowDirectoryMismatch: wf.allowDirectoryMismatch,
                confirmedDirectoryFingerprint: wf.confirmedDirectoryFingerprint
            )
        }
    }

    package static func parseOptionalTrigger(
        _ params: [String: JSONValue],
        now: Date = Date(),
        timeZone: TimeZone = .autoupdatingCurrent
    ) throws -> AgentScheduleTrigger? {
        let hasAt = params["at"] != nil && params["at"] != .null
        let hasIn = (params["in"] != nil && params["in"] != .null) || (params["in_seconds"] != nil && params["in_seconds"] != .null)
        let hasEvery = (params["every"] != nil && params["every"] != .null) || (params["every_minutes"] != nil && params["every_minutes"] != .null)
        let hasDaily = params["daily"] != nil && params["daily"] != .null
        let hasWeekly = params["weekly"] != nil && params["weekly"] != .null
        let hasCron = params["cron"] != nil && params["cron"] != .null

        let count = [hasAt, hasIn, hasEvery, hasDaily, hasWeekly, hasCron].filter { $0 }.count
        if count == 0 {
            return nil
        }
        guard count == 1 else {
            throw AgentScheduleError(
                "Trigger parameters are mutually exclusive; specify only one of 'at', 'in', 'every', 'daily', 'weekly', or 'cron'.",
                code: "invalid_params"
            )
        }

        if hasAt {
            guard let raw = params["at"]?.stringValue, let date = parseISO8601(raw) else {
                throw AgentScheduleError("Parameter 'at' must be a valid ISO-8601 timestamp (e.g. 2027-01-04T09:05:00+08:00).", code: "invalid_params")
            }
            return .once(at: date)
        }

        if hasIn {
            if params["in"] != nil && params["in_seconds"] != nil {
                throw AgentScheduleError("Specify either 'in' or 'in_seconds', not both.", code: "invalid_params")
            }
            let delaySeconds: Int
            if let seconds = params["in_seconds"]?.intValue {
                delaySeconds = seconds
            } else if let rawDelay = params["in"]?.stringValue {
                delaySeconds = try parseDelaySeconds(rawDelay)
            } else {
                throw AgentScheduleError("Parameter 'in' must be a duration such as '5m', '30s', or '2h'.", code: "invalid_params")
            }
            guard delaySeconds >= 1, delaySeconds <= 365 * 86_400 else {
                throw AgentScheduleError("Relative delay must be between 1 second and 365 days.", code: "invalid_params")
            }
            return .once(at: now.addingTimeInterval(TimeInterval(delaySeconds)))
        }

        if hasEvery {
            if params["every"] != nil && params["every_minutes"] != nil {
                throw AgentScheduleError("Specify either 'every' or 'every_minutes', not both.", code: "invalid_params")
            }
            let minutes: Int
            if let rawMinutes = params["every_minutes"]?.intValue {
                minutes = rawMinutes
            } else if let rawEvery = params["every"]?.stringValue {
                minutes = try parseRepeatingIntervalMinutes(rawEvery)
            } else {
                throw AgentScheduleError("Parameter 'every' must be an interval such as '15m' or '2h' (minimum 1m).", code: "invalid_params")
            }
            let trigger = AgentScheduleTrigger.interval(minutes: minutes, anchor: now)
            try trigger.validate(referenceDate: now, in: timeZone)
            return trigger
        }

        if hasDaily {
            guard let raw = params["daily"]?.stringValue else {
                throw AgentScheduleError("Parameter 'daily' must be HH:MM (e.g. 09:30).", code: "invalid_params")
            }
            let (hour, minute) = try parseHourMinute(raw)
            return .daily(hour: hour, minute: minute)
        }

        if hasWeekly {
            guard let raw = params["weekly"]?.stringValue else {
                throw AgentScheduleError("Parameter 'weekly' must be '<days>@HH:MM' (e.g. mon,fri@09:30).", code: "invalid_params")
            }
            let (weekdays, hour, minute) = try parseWeekly(raw)
            return .weekly(weekdays: weekdays, hour: hour, minute: minute).normalized()
        }

        guard let rawCron = params["cron"]?.stringValue else {
            throw AgentScheduleError("Parameter 'cron' must be a 5-field numeric cron expression.", code: "invalid_params")
        }
        let trigger = AgentScheduleTrigger.cron(expression: rawCron).normalized()
        try trigger.validate(referenceDate: now, in: timeZone)
        return trigger
    }

    package static func parseDelaySeconds(_ raw: String) throws -> Int {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard trimmed.count >= 2, let unit = trimmed.last, let value = Int(trimmed.dropLast()), value >= 1 else {
            throw AgentScheduleError("Invalid delay '\(raw)'. Use formats like 30s, 5m, 2h, or 1d.", code: "invalid_params")
        }
        let factor: Int
        switch unit {
        case "s": factor = 1
        case "m": factor = 60
        case "h": factor = 3_600
        case "d": factor = 86_400
        default:
            throw AgentScheduleError("Unsupported delay unit in '\(raw)'. Use s, m, h, or d.", code: "invalid_params")
        }
        let (seconds, overflow) = value.multipliedReportingOverflow(by: factor)
        guard !overflow, seconds >= 1, seconds <= 365 * 86_400 else {
            throw AgentScheduleError("Relative delay '\(raw)' must be between 1 second and 365 days.", code: "invalid_params")
        }
        return seconds
    }

    package static func parseRepeatingIntervalMinutes(_ raw: String) throws -> Int {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard trimmed.count >= 2, let unit = trimmed.last, let value = Int(trimmed.dropLast()), value >= 1 else {
            throw AgentScheduleError("Invalid repeating interval '\(raw)'. Use formats like 1m, 15m, 2h, or 1d (minimum 1m).", code: "invalid_params")
        }
        let factor: Int
        switch unit {
        case "m": factor = 1
        case "h": factor = 60
        case "d": factor = 1_440
        default:
            throw AgentScheduleError("Repeating interval '\(raw)' must use m, h, or d (minimum 1 minute).", code: "invalid_params")
        }
        let (minutes, overflow) = value.multipliedReportingOverflow(by: factor)
        guard !overflow,
              minutes >= AgentScheduleWire.minimumIntervalMinutes,
              minutes <= AgentScheduleWire.maximumIntervalMinutes else {
            throw AgentScheduleError(
                "Repeating interval '\(raw)' must be between \(AgentScheduleWire.minimumIntervalMinutes) minute and \(AgentScheduleWire.maximumIntervalMinutes) minutes.",
                code: "invalid_params"
            )
        }
        return minutes
    }

    package static func parseHourMinute(_ raw: String) throws -> (hour: Int, minute: Int) {
        let parts = raw.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: ":", omittingEmptySubsequences: false)
        guard
            parts.count == 2,
            parts[0].count >= 1, parts[0].count <= 2,
            parts[1].count == 2,
            parts[0].allSatisfy(\.isASCII), parts[1].allSatisfy(\.isASCII),
            let hour = Int(parts[0]),
            let minute = Int(parts[1]),
            (0...23).contains(hour),
            (0...59).contains(minute) else {
            throw AgentScheduleError("Invalid time '\(raw)'. Use 24-hour HH:MM (00:00–23:59).", code: "invalid_params")
        }
        return (hour, minute)
    }

    package static func parseWeekly(_ raw: String) throws -> ([AgentScheduleWeekday], Int, Int) {
        let parts = raw.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: "@", omittingEmptySubsequences: false)
        guard parts.count == 2 else {
            throw AgentScheduleError("Invalid weekly schedule '\(raw)'. Use '<weekdays>@HH:MM' (e.g. mon,fri@09:30).", code: "invalid_params")
        }
        let dayTokens = parts[0].split(separator: ",", omittingEmptySubsequences: false)
        guard !dayTokens.isEmpty else {
            throw AgentScheduleError("Specify at least one weekday before '@'.", code: "invalid_params")
        }
        var weekdays: [AgentScheduleWeekday] = []
        for token in dayTokens {
            guard let day = AgentScheduleWeekday.parse(String(token)) else {
                throw AgentScheduleError("Unknown weekday '\(token)'. Use sun..sat or 0..7.", code: "invalid_params")
            }
            weekdays.append(day)
        }
        let (hour, minute) = try parseHourMinute(String(parts[1]))
        return (Array(Set(weekdays)).sorted(), hour, minute)
    }

    package static func parseISO8601(_ raw: String) -> Date? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let withFractional = ISO8601DateFormatter()
        withFractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = withFractional.date(from: trimmed) {
            return date
        }
        let standard = ISO8601DateFormatter()
        standard.formatOptions = [.withInternetDateTime]
        return standard.date(from: trimmed)
    }

    package static func encodeResponse(_ response: AgentScheduleResponse) throws -> [String: JSONValue] {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(response)
        let value = try JSONDecoder().decode(JSONValue.self, from: data)
        guard case let .object(dict) = value else {
            throw AgentScheduleError("Failed to encode schedule response.", code: "encoding_error")
        }
        return dict
    }

    // MARK: - Private

    private static func parseActionDraft(
        _ params: [String: JSONValue],
        defaultSelfAgentID: AgentID?
    ) throws -> AgentScheduleActionDraft {
        guard let actionType = params["action_type"]?.stringValue else {
            throw AgentScheduleError("Parameter 'action_type' must be 'message' or 'workflow'.", code: "invalid_params")
        }
        switch actionType {
        case "message":
            let forbiddenWorkflowKeys = ["definition_id", "room_id", "initial_input", "preset_options", "commit", "acceptance", "publish", "requires_artifacts", "max_rounds", "role_bindings", "role_launch_specs"]
            if forbiddenWorkflowKeys.contains(where: { params[$0] != nil }) {
                throw AgentScheduleError("Workflow parameters cannot be combined with 'action_type: \"message\"'.", code: "invalid_params")
            }
            let agentID: AgentID
            if let rawAgent = params["agent_id"]?.stringValue {
                guard let parsed = AgentID(rawValue: rawAgent) else {
                    throw AgentScheduleError("Parameter 'agent_id' must be a valid Agent ID (<hostUUID>/<paneUUID>).", code: "invalid_params")
                }
                agentID = parsed
            } else if let defaultSelfAgentID {
                agentID = defaultSelfAgentID
            } else {
                throw AgentScheduleError("Parameter 'agent_id' is required for message schedules.", code: "invalid_params")
            }
            guard let text = params["text"]?.stringValue else {
                throw AgentScheduleError("Parameter 'text' is required for message schedules.", code: "invalid_params")
            }
            try AgentScheduleWire.validatePlainText(text, fieldName: "Message text", allowEmpty: false)
            return .sendAgentMessage(agentID: agentID, text: text)

        case "workflow":
            if params["agent_id"] != nil || params["text"] != nil {
                throw AgentScheduleError("Message parameters ('agent_id', 'text') cannot be combined with 'action_type: \"workflow\"'.", code: "invalid_params")
            }
            let definitionID = try requireUUID(params, "definition_id")
            let roomID = try requireUUID(params, "room_id")
            let initialInputText: String
            if let rawInput = params["initial_input"], rawInput != .null {
                guard let str = rawInput.stringValue else {
                    throw AgentScheduleError("Parameter 'initial_input' must be a string.", code: "invalid_params")
                }
                initialInputText = str
            } else {
                initialInputText = ""
            }
            try AgentScheduleWire.validatePlainText(initialInputText, fieldName: "Workflow initial input", allowEmpty: true)
            let presetOptions = try parsePresetOptions(params, fallback: nil)
            let roleBindings = try parseRoleBindings(params) ?? [:]
            let roleLaunchSpecs = try parseRoleLaunchSpecs(params) ?? [:]
            let authSeconds = try optionalInt(params, "authorization_duration_seconds") ?? AgentScheduleWire.defaultAuthorizationDurationSeconds
            let notifyOnAgentCompletion = try optionalBool(params, "notify_on_agent_completion")
            let allowDirMismatch = try optionalBool(params, "allow_directory_mismatch")
            let dirFingerprint = params["confirmed_directory_fingerprint"]?.stringValue
            return .startWorkflow(
                definitionID: definitionID,
                roomID: roomID,
                initialInputText: initialInputText,
                presetOptions: presetOptions,
                roleBindings: roleBindings,
                roleLaunchSpecs: roleLaunchSpecs,
                authorizationDurationSeconds: authSeconds,
                notifyOnAgentCompletion: notifyOnAgentCompletion,
                allowDirectoryMismatch: allowDirMismatch,
                confirmedDirectoryFingerprint: dirFingerprint
            )

        default:
            throw AgentScheduleError(
                "Unsupported action_type '\(actionType)'. Only 'message' and 'workflow' are supported.",
                code: "invalid_params"
            )
        }
    }

    private static func parseBusyPolicy(
        _ params: [String: JSONValue],
        defaultPolicy: AgentScheduleBusyPolicy
    ) throws -> AgentScheduleBusyPolicy {
        let rawPolicy = params["busy_policy"]?.stringValue
        let rawDelay = try optionalInt(params, "max_delay_minutes")

        if params["busy_policy"] != nil && rawPolicy == nil {
            throw AgentScheduleError("Parameter 'busy_policy' must be 'skip' or 'defer'.", code: "invalid_params")
        }

        switch rawPolicy {
        case nil:
            if let rawDelay {
                let policy = AgentScheduleBusyPolicy.deferRetry(maxDelayMinutes: rawDelay)
                try policy.validate()
                return policy
            }
            return defaultPolicy
        case "skip":
            guard rawDelay == nil else {
                throw AgentScheduleError("Parameter 'max_delay_minutes' is only valid when 'busy_policy' is 'defer'.", code: "invalid_params")
            }
            return .skip
        case "defer", "defer_retry":
            guard let rawDelay else {
                throw AgentScheduleError("Parameter 'max_delay_minutes' is required when 'busy_policy' is 'defer'.", code: "invalid_params")
            }
            let policy = AgentScheduleBusyPolicy.deferRetry(maxDelayMinutes: rawDelay)
            try policy.validate()
            return policy
        default:
            throw AgentScheduleError("Parameter 'busy_policy' must be 'skip' or 'defer'.", code: "invalid_params")
        }
    }

    private static func parsePresetOptions(
        _ params: [String: JSONValue],
        fallback: AgentWorkflowPresetOptions?
    ) throws -> AgentWorkflowPresetOptions? {
        let topLevelKeys = ["commit", "acceptance", "publish", "requires_artifacts", "max_rounds"]
        let hasTopLevel = topLevelKeys.contains { params[$0] != nil && params[$0] != .null }
        if let rawPreset = params["preset_options"], rawPreset != .null {
            guard !hasTopLevel else {
                throw AgentScheduleError("Specify either 'preset_options' or top-level preset flags, not both.", code: "invalid_params")
            }
            guard case let .object(dict) = rawPreset else {
                throw AgentScheduleError("Parameter 'preset_options' must be a JSON object.", code: "invalid_params")
            }
            let allowed: Set<String> = ["commit", "acceptance", "publish", "requiresArtifacts", "maximumRounds"]
            let unknown = Set(dict.keys).subtracting(allowed)
            guard unknown.isEmpty else {
                throw AgentScheduleError("Unknown preset_options key(s): \(unknown.sorted().joined(separator: ", ")).", code: "invalid_params")
            }
            let data = try JSONEncoder().encode(rawPreset)
            let decoded = try JSONDecoder().decode(AgentWorkflowPresetOptions.self, from: data)
            return decoded.isEmpty ? nil : decoded
        }
        guard hasTopLevel else {
            return fallback
        }
        let commitOpt = try optionalBool(params, "commit") ?? fallback?.commit
        let publishOpt = try optionalBool(params, "publish") ?? fallback?.publish
        let artifactsOpt = try optionalBool(params, "requires_artifacts") ?? fallback?.requiresArtifacts
        let maxRoundsOpt = try optionalInt(params, "max_rounds") ?? fallback?.maximumRounds
        let acceptanceOpt = try optionalBool(params, "acceptance") ?? fallback?.acceptance
        let opts = AgentWorkflowPresetOptions(
            commit: commitOpt,
            acceptance: acceptanceOpt,
            publish: publishOpt,
            requiresArtifacts: artifactsOpt,
            maximumRounds: maxRoundsOpt
        )
        return opts.isEmpty ? nil : opts
    }

    private static func parseRoleBindings(_ params: [String: JSONValue]) throws -> [UUID: AgentWorkflowTarget]? {
        guard let raw = params["role_bindings"], raw != .null else { return nil }
        guard case let .object(dict) = raw else {
            throw AgentScheduleError("Parameter 'role_bindings' must be a JSON object mapping role UUIDs to AgentWorkflowTarget objects {\"hostID\",\"windowID\",\"paneID\"}.", code: "invalid_params")
        }
        var result: [UUID: AgentWorkflowTarget] = [:]
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()
        for (key, value) in dict {
            guard let roleID = UUID(uuidString: key) else {
                throw AgentScheduleError("Invalid role UUID '\(key)' in role_bindings.", code: "invalid_params")
            }
            guard case let .object(targetDict) = value else {
                throw AgentScheduleError(
                    "Invalid target for role '\(key)' in role_bindings: expected an AgentWorkflowTarget JSON object {\"hostID\":\"<UUID>\",\"windowID\":\"<UUID>\",\"paneID\":\"<UUID>\"} (not a bare Agent ID string).",
                    code: "invalid_params"
                )
            }
            let unknownTargetKeys = Set(targetDict.keys).subtracting(allowedRoleBindingKeys)
            guard unknownTargetKeys.isEmpty else {
                throw AgentScheduleError(
                    "Unsupported role_bindings field(s) for role '\(key)': \(unknownTargetKeys.sorted().joined(separator: ", ")).",
                    code: "invalid_params"
                )
            }
            do {
                let data = try encoder.encode(value)
                result[roleID] = try decoder.decode(AgentWorkflowTarget.self, from: data)
            } catch {
                throw AgentScheduleError(
                    "Invalid AgentWorkflowTarget for role '\(key)' in role_bindings; expected {\"hostID\":\"<UUID>\",\"windowID\":\"<UUID>\",\"paneID\":\"<UUID>\"}: \(error.localizedDescription)",
                    code: "invalid_params"
                )
            }
        }
        return result
    }

    private static func parseRoleLaunchSpecs(_ params: [String: JSONValue]) throws -> [UUID: AgentWorkflowAgentLaunchSpec]? {
        guard let raw = params["role_launch_specs"], raw != .null else { return nil }
        guard case let .object(dict) = raw else {
            throw AgentScheduleError("Parameter 'role_launch_specs' must be a JSON object mapping role UUIDs to launch specs.", code: "invalid_params")
        }
        var result: [UUID: AgentWorkflowAgentLaunchSpec] = [:]
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()
        for (key, value) in dict {
            guard let roleID = UUID(uuidString: key) else {
                throw AgentScheduleError("Invalid role UUID '\(key)' in role_launch_specs.", code: "invalid_params")
            }
            guard case let .object(specDict) = value else {
                throw AgentScheduleError("Invalid launch spec for role '\(key)' in role_launch_specs: expected a JSON object.", code: "invalid_params")
            }
            let unknownSpecKeys = Set(specDict.keys).subtracting(allowedLaunchSpecKeys)
            guard unknownSpecKeys.isEmpty else {
                throw AgentScheduleError(
                    "Unsupported role_launch_specs field(s) for role '\(key)': \(unknownSpecKeys.sorted().joined(separator: ", ")).",
                    code: "invalid_params"
                )
            }
            let data = try encoder.encode(value)
            result[roleID] = try decoder.decode(AgentWorkflowAgentLaunchSpec.self, from: data)
        }
        return result
    }

    private static func optionalBool(_ params: [String: JSONValue], _ key: String) throws -> Bool? {
        guard let raw = params[key], raw != .null else { return nil }
        guard let value = raw.boolValue else {
            throw AgentScheduleError("Parameter '\(key)' must be a boolean.", code: "invalid_params")
        }
        return value
    }

    private static func optionalInt(_ params: [String: JSONValue], _ key: String) throws -> Int? {
        guard let raw = params[key], raw != .null else { return nil }
        guard let value = raw.intValue else {
            throw AgentScheduleError("Parameter '\(key)' must be an integer.", code: "invalid_params")
        }
        return value
    }
}
