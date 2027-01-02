import Foundation

public struct AgentScheduleError: LocalizedError, Equatable, Sendable {
    public let code: String
    public let message: String

    public init(_ message: String, code: String = "invalid_schedule") {
        self.code = code
        self.message = message
    }

    public var errorDescription: String? {
        message
    }
}

public enum AgentScheduleWire {
    public static let version = 1
    public static let archiveSchemaVersion = 1
    public static let maximumEncodedBytes = 256 * 1_024
    public static let maximumNameBytes = 256
    public static let maximumHistoryCount = 20
    public static let maximumAgentSelfSchedules = 20
    public static let minimumIntervalMinutes = 1
    public static let maximumIntervalMinutes = 525_600
    public static let oneShotCatchUpWindowSeconds: TimeInterval = 86_400
    public static let minimumDeferRetryMinutes = 1
    public static let maximumDeferRetryMinutes = 1_440
    public static let defaultAuthorizationDurationSeconds = 3_600
    public static let minimumAuthorizationDurationSeconds = 60
    public static let maximumAuthorizationDurationSeconds = 7 * 86_400
    public static let maximumMessageTextBytes = AgentChatWire.maximumInputBytes

    public static func validateName(_ name: String) throws -> String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw AgentScheduleError("Enter a name for this schedule.")
        }
        guard trimmed.utf8.count <= maximumNameBytes else {
            throw AgentScheduleError("Schedule name must be at most \(maximumNameBytes) UTF-8 bytes.")
        }
        guard !trimmed.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
            throw AgentScheduleError("Schedule name cannot contain control characters.")
        }
        return trimmed
    }

    public static func validatePlainText(
        _ text: String,
        fieldName: String = "Message text",
        allowEmpty: Bool = false,
        maxBytes: Int = maximumMessageTextBytes
    ) throws {
        if !allowEmpty {
            guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw AgentScheduleError("\(fieldName) cannot be empty.")
            }
        }
        guard text.utf8.count <= maxBytes else {
            throw AgentScheduleError("\(fieldName) exceeds the \(maxBytes)-byte UTF-8 limit (\(text.utf8.count) bytes).")
        }
        let validScalars = text.unicodeScalars.allSatisfy {
            !CharacterSet.controlCharacters.contains($0) || $0 == "\n" || $0 == "\t"
        }
        guard validScalars else {
            throw AgentScheduleError("\(fieldName) contains unsupported control characters.")
        }
    }

    /// Overhead added when `AgentMessage` appends `\n\n[CtrlX message: <UUID>]`.
    public static let trackedMessageOverheadBytes = "\n\n[CtrlX message: \(UUID().uuidString)]".utf8.count

    public static func validateMessageDeliverySize(_ text: String, pluginMaximumInputBytes: Int?) throws {
        try validatePlainText(text, fieldName: "Message text", allowEmpty: false, maxBytes: maximumMessageTextBytes)
        guard let limit = pluginMaximumInputBytes, limit > 0 else {
            throw AgentScheduleError("The target Agent does not currently accept workflow/scheduled message input.")
        }
        let finalBytes = text.utf8.count + trackedMessageOverheadBytes
        guard finalBytes <= limit else {
            throw AgentScheduleError("Formatted message (\(finalBytes) bytes including tracking tag) exceeds the target Agent's \(limit)-byte input limit.")
        }
    }
}

public enum AgentScheduleWeekday: String, Codable, CaseIterable, Hashable, Sendable, Comparable {
    case sunday
    case monday
    case tuesday
    case wednesday
    case thursday
    case friday
    case saturday

    public var calendarWeekday: Int {
        switch self {
        case .sunday: 1
        case .monday: 2
        case .tuesday: 3
        case .wednesday: 4
        case .thursday: 5
        case .friday: 6
        case .saturday: 7
        }
    }

    public var cronValue: Int {
        calendarWeekday - 1
    }

    public var shortTitle: String {
        switch self {
        case .sunday: "Sun"
        case .monday: "Mon"
        case .tuesday: "Tue"
        case .wednesday: "Wed"
        case .thursday: "Thu"
        case .friday: "Fri"
        case .saturday: "Sat"
        }
    }

    public static func < (lhs: Self, rhs: Self) -> Bool {
        lhs.calendarWeekday < rhs.calendarWeekday
    }

    public static func parse(_ raw: String) -> Self? {
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "sun", "sunday", "0", "7": .sunday
        case "mon", "monday", "1": .monday
        case "tue", "tues", "tuesday", "2": .tuesday
        case "wed", "wednesday", "3": .wednesday
        case "thu", "thur", "thurs", "thursday", "4": .thursday
        case "fri", "friday", "5": .friday
        case "sat", "saturday", "6": .saturday
        default: nil
        }
    }
}

public enum AgentScheduleTrigger: Codable, Equatable, Hashable, Sendable {
    case once(at: Date)
    case interval(minutes: Int, anchor: Date)
    case daily(hour: Int, minute: Int)
    case weekly(weekdays: [AgentScheduleWeekday], hour: Int, minute: Int)
    case cron(expression: String)

    public var isRepeating: Bool {
        if case .once = self { return false }
        return true
    }

    public var usesHostCalendarTimeZone: Bool {
        switch self {
        case .daily, .weekly, .cron: true
        case .once, .interval: false
        }
    }

    public func normalized() -> Self {
        switch self {
        case let .weekly(weekdays, hour, minute):
            let unique = Array(Set(weekdays)).sorted()
            return .weekly(weekdays: unique, hour: hour, minute: minute)
        case let .cron(expression):
            let normalized = expression.split(whereSeparator: { $0 == " " || $0 == "\t" }).joined(separator: " ")
            return .cron(expression: normalized)
        default:
            return self
        }
    }

    public func validate(referenceDate: Date = Date(), in timeZone: TimeZone = .current) throws {
        switch self {
        case .once:
            break
        case let .interval(minutes, _):
            guard minutes >= AgentScheduleWire.minimumIntervalMinutes, minutes <= AgentScheduleWire.maximumIntervalMinutes else {
                throw AgentScheduleError("Interval must be between \(AgentScheduleWire.minimumIntervalMinutes) minute and \(AgentScheduleWire.maximumIntervalMinutes) minutes.")
            }
        case let .daily(hour, minute):
            guard (0...23).contains(hour), (0...59).contains(minute) else {
                throw AgentScheduleError("Daily time must use hour 0-23 and minute 0-59.")
            }
        case let .weekly(weekdays, hour, minute):
            guard !weekdays.isEmpty else {
                throw AgentScheduleError("Select at least one weekday for a weekly schedule.")
            }
            guard (0...23).contains(hour), (0...59).contains(minute) else {
                throw AgentScheduleError("Weekly time must use hour 0-23 and minute 0-59.")
            }
        case let .cron(expression):
            let parsed = try AgentScheduleCronExpression(expression)
            guard parsed.nextDate(after: referenceDate, in: timeZone) != nil else {
                throw AgentScheduleError("Cron expression '\(parsed.rawValue)' has no reachable fire time.")
            }
        }
    }

    /// Computes the earliest fire time strictly greater than `date` in `timeZone`.
    public func nextFireDate(after date: Date, in timeZone: TimeZone) -> Date? {
        switch self {
        case let .once(at):
            return at > date ? at : nil

        case let .interval(minutes, anchor):
            guard minutes >= AgentScheduleWire.minimumIntervalMinutes,
                  minutes <= AgentScheduleWire.maximumIntervalMinutes else { return nil }
            let period = TimeInterval(minutes) * 60
            if anchor > date {
                return anchor
            }
            let elapsed = date.timeIntervalSince(anchor)
            let steps = floor(elapsed / period) + 1
            var candidate = anchor.addingTimeInterval(steps * period)
            // Guard against sub-nanosecond floating point edge right on a boundary.
            if candidate <= date {
                candidate = candidate.addingTimeInterval(period)
            }
            return candidate

        case let .daily(hour, minute):
            guard (0...23).contains(hour), (0...59).contains(minute) else { return nil }
            return Self.nextCalendarFire(
                after: date,
                in: timeZone,
                weekdays: nil,
                hour: hour,
                minute: minute
            )

        case let .weekly(weekdays, hour, minute):
            guard !weekdays.isEmpty, (0...23).contains(hour), (0...59).contains(minute) else { return nil }
            let allowed = Set(weekdays.map(\.cronValue))
            return Self.nextCalendarFire(
                after: date,
                in: timeZone,
                weekdays: allowed,
                hour: hour,
                minute: minute
            )

        case let .cron(expression):
            guard let parsed = try? AgentScheduleCronExpression(expression) else { return nil }
            return parsed.nextDate(after: date, in: timeZone)
        }
    }

    public func previewNextFireDates(count: Int, after date: Date, in timeZone: TimeZone) -> [Date] {
        guard count > 0 else { return [] }
        var results: [Date] = []
        var cursor = date
        for _ in 0..<count {
            guard let next = nextFireDate(after: cursor, in: timeZone) else { break }
            results.append(next)
            cursor = next
        }
        return results
    }

    public var summaryText: String {
        switch self {
        case let .once(at):
            let formatter = ISO8601DateFormatter()
            return "Once at \(formatter.string(from: at))"
        case let .interval(minutes, _):
            if minutes % 60 == 0 {
                let hours = minutes / 60
                return hours == 1 ? "Every 1 hour" : "Every \(hours) hours"
            }
            return minutes == 1 ? "Every 1 minute" : "Every \(minutes) minutes"
        case let .daily(hour, minute):
            return String(format: "Daily at %02d:%02d", hour, minute)
        case let .weekly(weekdays, hour, minute):
            let days = Array(Set(weekdays)).sorted().map(\.shortTitle).joined(separator: ", ")
            return String(format: "Weekly %@ at %02d:%02d", days, hour, minute)
        case let .cron(expression):
            return "Cron \(expression)"
        }
    }

    private static func nextCalendarFire(
        after date: Date,
        in timeZone: TimeZone,
        weekdays: Set<Int>?,
        hour: Int,
        minute: Int
    ) -> Date? {
        let calendar = AgentScheduleCalendarMath.gregorianCalendar(in: timeZone)
        let start = calendar.dateComponents([.year, .month, .day], from: date)
        guard var year = start.year, var month = start.month, var day = start.day else { return nil }

        // Scan up to 400 days (covers any DST transition and weekly match).
        for _ in 0..<400 {
            let matchesWeekday: Bool
            if let weekdays {
                let dow = AgentScheduleCalendarMath.cronWeekday(year: year, month: month, day: day)
                matchesWeekday = weekdays.contains(dow)
            } else {
                matchesWeekday = true
            }
            if matchesWeekday,
               let candidate = AgentScheduleCalendarMath.firstWallClockDate(
                year: year,
                month: month,
                day: day,
                hour: hour,
                minute: minute,
                in: timeZone
               ),
               candidate > date {
                return candidate
            }
            // Advance one civil day cleanly without DST drift.
            let maxDay = AgentScheduleCalendarMath.daysInMonth(year: year, month: month)
            if day < maxDay {
                day += 1
            } else if month < 12 {
                day = 1
                month += 1
            } else {
                day = 1
                month = 1
                year += 1
            }
        }
        return nil
    }
}

public enum AgentScheduleBusyPolicy: Codable, Equatable, Hashable, Sendable {
    case skip
    case deferRetry(maxDelayMinutes: Int)

    public func validate() throws {
        if case let .deferRetry(maxDelayMinutes) = self {
            guard (AgentScheduleWire.minimumDeferRetryMinutes...AgentScheduleWire.maximumDeferRetryMinutes).contains(maxDelayMinutes) else {
                throw AgentScheduleError("Defer retry window must be between \(AgentScheduleWire.minimumDeferRetryMinutes) and \(AgentScheduleWire.maximumDeferRetryMinutes) minutes.")
            }
        }
    }

    public var summaryText: String {
        switch self {
        case .skip: "Skip if busy"
        case let .deferRetry(minutes): "Defer up to \(minutes)m if busy"
        }
    }
}

public enum AgentScheduleOwnerScope: Codable, Equatable, Hashable, Sendable {
    case operatorManaged
    case orbieManaged
    case agentSelf(agentID: AgentID, pluginID: String, conversationID: String)

    public var isAgentSelf: Bool {
        if case .agentSelf = self { return true }
        return false
    }

    public var agentSelfOwnerID: AgentID? {
        if case let .agentSelf(agentID, _, _) = self { return agentID }
        return nil
    }

    public func matchesAgentSelf(agentID: AgentID, pluginID: String, conversationID: String) -> Bool {
        guard case let .agentSelf(ownerAgentID, ownerPluginID, ownerConversationID) = self else { return false }
        return ownerAgentID == agentID && ownerPluginID == pluginID && !ownerConversationID.isEmpty && ownerConversationID == conversationID
    }
}

/// Pinned durable identity snapshot for a target Agent or bound Workflow role.
public struct AgentSchedulePinnedAgent: Codable, Equatable, Hashable, Sendable {
    public let agentID: AgentID
    public let hostID: UUID
    public let pluginID: String
    public let conversationID: String
    public let workingDirectory: String
    public let displayName: String?

    public init(
        agentID: AgentID,
        hostID: UUID,
        pluginID: String,
        conversationID: String,
        workingDirectory: String,
        displayName: String? = nil
    ) {
        self.agentID = agentID
        self.hostID = hostID
        self.pluginID = pluginID
        self.conversationID = conversationID
        self.workingDirectory = workingDirectory
        self.displayName = displayName
    }

    public func matchesLiveIdentity(
        pluginID: String,
        conversationID: String,
        workingDirectory: String
    ) -> Bool {
        self.pluginID == pluginID
            && !self.conversationID.isEmpty
            && self.conversationID == conversationID
            && !self.workingDirectory.isEmpty
            && self.workingDirectory == workingDirectory
    }
}

public struct AgentScheduleMessageAction: Codable, Equatable, Hashable, Sendable {
    public let agentID: AgentID
    public let displayName: String?
    public let expectedPluginID: String
    public let expectedConversationID: String
    public let expectedWorkingDirectory: String
    public let text: String

    public init(
        agentID: AgentID,
        displayName: String? = nil,
        expectedPluginID: String,
        expectedConversationID: String,
        expectedWorkingDirectory: String,
        text: String
    ) {
        self.agentID = agentID
        self.displayName = displayName
        self.expectedPluginID = expectedPluginID
        self.expectedConversationID = expectedConversationID
        self.expectedWorkingDirectory = expectedWorkingDirectory
        self.text = text
    }
}

public struct AgentScheduleWorkflowAction: Codable, Equatable, Sendable {
    public let definitionID: UUID
    public let definitionName: String?
    public let expectedRevision: Int
    public let presetOptions: AgentWorkflowPresetOptions?
    public let roomID: UUID
    public let roomName: String?
    public let initialInputText: String
    public let roleBindings: [UUID: AgentWorkflowTarget]
    public let roleLaunchSpecs: [UUID: AgentWorkflowAgentLaunchSpec]
    public let pinnedRoleSnapshots: [UUID: AgentSchedulePinnedAgent]
    public let authorizationDurationSeconds: Int
    public let notifyOnAgentCompletion: Bool?
    public let allowDirectoryMismatch: Bool?
    public let confirmedDirectoryFingerprint: String?

    public init(
        definitionID: UUID,
        definitionName: String? = nil,
        expectedRevision: Int,
        presetOptions: AgentWorkflowPresetOptions? = nil,
        roomID: UUID,
        roomName: String? = nil,
        initialInputText: String = "",
        roleBindings: [UUID: AgentWorkflowTarget] = [:],
        roleLaunchSpecs: [UUID: AgentWorkflowAgentLaunchSpec] = [:],
        pinnedRoleSnapshots: [UUID: AgentSchedulePinnedAgent] = [:],
        authorizationDurationSeconds: Int = AgentScheduleWire.defaultAuthorizationDurationSeconds,
        notifyOnAgentCompletion: Bool? = nil,
        allowDirectoryMismatch: Bool? = nil,
        confirmedDirectoryFingerprint: String? = nil
    ) {
        self.definitionID = definitionID
        self.definitionName = definitionName
        self.expectedRevision = expectedRevision
        self.presetOptions = presetOptions
        self.roomID = roomID
        self.roomName = roomName
        self.initialInputText = initialInputText
        self.roleBindings = roleBindings
        self.roleLaunchSpecs = roleLaunchSpecs
        self.pinnedRoleSnapshots = pinnedRoleSnapshots
        self.authorizationDurationSeconds = authorizationDurationSeconds
        self.notifyOnAgentCompletion = notifyOnAgentCompletion
        self.allowDirectoryMismatch = allowDirectoryMismatch
        self.confirmedDirectoryFingerprint = confirmedDirectoryFingerprint
    }
}

/// Strictly closed action set: only tracked Agent messages and Workflow starts.
/// No shell, webhook, or file-watcher actions exist (TC45).
public enum AgentScheduleAction: Codable, Equatable, Sendable {
    case sendAgentMessage(AgentScheduleMessageAction)
    case startWorkflow(AgentScheduleWorkflowAction)

    public var kindTitle: String {
        switch self {
        case .sendAgentMessage: "Agent Message"
        case .startWorkflow: "Workflow"
        }
    }
}

public enum AgentScheduleTriggerKind: String, Codable, Equatable, Sendable {
    case scheduled
    case manual
}

public enum AgentScheduleRunOutcome: String, Codable, Equatable, Sendable {
    case succeeded
    case failed
    case skipped
    case missed
    case uncertain

    public var title: String {
        switch self {
        case .succeeded: "Succeeded"
        case .failed: "Failed"
        case .skipped: "Skipped"
        case .missed: "Missed"
        case .uncertain: "Uncertain"
        }
    }
}

public enum AgentScheduleFirePhase: String, Codable, Equatable, Sendable {
    case deferredWaiting
    case dispatched
}

public struct AgentScheduleInFlightFire: Codable, Equatable, Sendable {
    public let fireID: UUID
    public let triggerKind: AgentScheduleTriggerKind
    public let scheduledFor: Date
    public let claimedAt: Date
    public var dispatchedAt: Date?
    public var phase: AgentScheduleFirePhase
    public var deferDeadline: Date?
    public var lastDeferReason: String?
    public var attemptCount: Int
    public var targetSummary: String?
    /// Immutable snapshot of the action actually dispatched so edits mid-flight cannot corrupt reconciliation (R3).
    public var dispatchedAction: AgentScheduleAction?
    /// Persisted when an Orbie caller initiates a manual run so deferred dispatch still enforces `OrbieDirectoryGuard` (R5).
    public var enforceOrbieDirectoryGuard: Bool?

    public init(
        fireID: UUID,
        triggerKind: AgentScheduleTriggerKind,
        scheduledFor: Date,
        claimedAt: Date,
        dispatchedAt: Date? = nil,
        phase: AgentScheduleFirePhase,
        deferDeadline: Date? = nil,
        lastDeferReason: String? = nil,
        attemptCount: Int = 1,
        targetSummary: String? = nil,
        dispatchedAction: AgentScheduleAction? = nil,
        enforceOrbieDirectoryGuard: Bool? = nil
    ) {
        self.fireID = fireID
        self.triggerKind = triggerKind
        self.scheduledFor = scheduledFor
        self.claimedAt = claimedAt
        self.dispatchedAt = dispatchedAt
        self.phase = phase
        self.deferDeadline = deferDeadline
        self.lastDeferReason = lastDeferReason
        self.attemptCount = attemptCount
        self.targetSummary = targetSummary
        self.dispatchedAction = dispatchedAction
        self.enforceOrbieDirectoryGuard = enforceOrbieDirectoryGuard
    }
}

public struct AgentScheduleRunRecord: Codable, Equatable, Identifiable, Sendable {
    public var id: UUID { fireID }
    public let fireID: UUID
    public let triggerKind: AgentScheduleTriggerKind
    public let scheduledFor: Date
    public let startedAt: Date
    public let finishedAt: Date
    public let outcome: AgentScheduleRunOutcome
    public let detail: String?
    public let messageID: UUID?
    public let workflowRunID: UUID?
    public let targetAgentID: AgentID?

    public init(
        fireID: UUID,
        triggerKind: AgentScheduleTriggerKind,
        scheduledFor: Date,
        startedAt: Date,
        finishedAt: Date,
        outcome: AgentScheduleRunOutcome,
        detail: String? = nil,
        messageID: UUID? = nil,
        workflowRunID: UUID? = nil,
        targetAgentID: AgentID? = nil
    ) {
        self.fireID = fireID
        self.triggerKind = triggerKind
        self.scheduledFor = scheduledFor
        self.startedAt = startedAt
        self.finishedAt = finishedAt
        self.outcome = outcome
        self.detail = detail
        self.messageID = messageID
        self.workflowRunID = workflowRunID
        self.targetAgentID = targetAgentID
    }
}

public struct AgentSchedule: Codable, Equatable, Identifiable, Sendable {
    public let id: UUID
    public let hostID: UUID
    public var revision: Int
    public var name: String
    public var enabled: Bool
    public var needsReconfirmation: Bool
    public var pausedReason: String?
    public var ownerScope: AgentScheduleOwnerScope
    public var trigger: AgentScheduleTrigger
    public var timeZoneID: String
    public var action: AgentScheduleAction
    public var busyPolicy: AgentScheduleBusyPolicy
    public var notifyOnCompletion: Bool
    public var notifyOnFailure: Bool
    public var nextRunAt: Date?
    /// Dedicated persisted reference to this schedule's active Workflow Run (independent of 20-item `recentRuns`).
    public var activeRunID: UUID?
    public var inFlightFire: AgentScheduleInFlightFire?
    public var lastRun: AgentScheduleRunRecord?
    public var recentRuns: [AgentScheduleRunRecord]
    public let createdAt: Date
    public var updatedAt: Date

    public init(
        id: UUID = UUID(),
        hostID: UUID,
        revision: Int = 1,
        name: String,
        enabled: Bool = true,
        needsReconfirmation: Bool = false,
        pausedReason: String? = nil,
        ownerScope: AgentScheduleOwnerScope = .operatorManaged,
        trigger: AgentScheduleTrigger,
        timeZoneID: String,
        action: AgentScheduleAction,
        busyPolicy: AgentScheduleBusyPolicy = .skip,
        notifyOnCompletion: Bool = false,
        notifyOnFailure: Bool = true,
        nextRunAt: Date?,
        activeRunID: UUID? = nil,
        inFlightFire: AgentScheduleInFlightFire? = nil,
        lastRun: AgentScheduleRunRecord? = nil,
        recentRuns: [AgentScheduleRunRecord] = [],
        createdAt: Date = Date(),
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.hostID = hostID
        self.revision = revision
        self.name = name
        self.enabled = enabled
        self.needsReconfirmation = needsReconfirmation
        self.pausedReason = pausedReason
        self.ownerScope = ownerScope
        self.trigger = trigger
        self.timeZoneID = timeZoneID
        self.action = action
        self.busyPolicy = busyPolicy
        self.notifyOnCompletion = notifyOnCompletion
        self.notifyOnFailure = notifyOnFailure
        self.nextRunAt = nextRunAt
        self.activeRunID = activeRunID
        self.inFlightFire = inFlightFire
        self.lastRun = lastRun
        self.recentRuns = recentRuns
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }

    public mutating func appendRunRecord(_ record: AgentScheduleRunRecord) {
        lastRun = record
        recentRuns.removeAll { $0.fireID == record.fireID }
        recentRuns.insert(record, at: 0)
        if recentRuns.count > AgentScheduleWire.maximumHistoryCount {
            recentRuns = Array(recentRuns.prefix(AgentScheduleWire.maximumHistoryCount))
        }
    }
}

public struct AgentScheduleSummary: Codable, Equatable, Identifiable, Sendable {
    public let id: UUID
    public let hostID: UUID
    public let revision: Int
    public let name: String
    public let enabled: Bool
    public let needsReconfirmation: Bool
    public let pausedReason: String?
    public let ownerScope: AgentScheduleOwnerScope
    public let trigger: AgentScheduleTrigger
    public let timeZoneID: String
    public let actionKindTitle: String
    public let targetTitle: String
    public let busyPolicy: AgentScheduleBusyPolicy
    public let nextRunAt: Date?
    public let activeRunID: UUID?
    public let inFlightPhase: AgentScheduleFirePhase?
    public let deferDeadline: Date?
    public let lastOutcome: AgentScheduleRunOutcome?
    public let lastFinishedAt: Date?

    public init(_ schedule: AgentSchedule) {
        self.id = schedule.id
        self.hostID = schedule.hostID
        self.revision = schedule.revision
        self.name = schedule.name
        self.enabled = schedule.enabled
        self.needsReconfirmation = schedule.needsReconfirmation
        self.pausedReason = schedule.pausedReason
        self.ownerScope = schedule.ownerScope
        self.trigger = schedule.trigger
        self.timeZoneID = schedule.timeZoneID
        self.actionKindTitle = schedule.action.kindTitle
        switch schedule.action {
        case let .sendAgentMessage(msg):
            self.targetTitle = msg.displayName ?? msg.agentID.rawValue
        case let .startWorkflow(wf):
            self.targetTitle = wf.definitionName ?? wf.definitionID.uuidString
        }
        self.busyPolicy = schedule.busyPolicy
        self.nextRunAt = schedule.nextRunAt
        self.activeRunID = schedule.activeRunID
        self.inFlightPhase = schedule.inFlightFire?.phase
        self.deferDeadline = schedule.inFlightFire?.deferDeadline
        self.lastOutcome = schedule.lastRun?.outcome
        self.lastFinishedAt = schedule.lastRun?.finishedAt
    }
}

public struct AgentScheduleArchive: Codable, Equatable, Sendable {
    public var schemaVersion: Int
    public var hostID: UUID
    public var schedules: [AgentSchedule]
    /// Bounded ring of stably identified schedule notification events already delivered (TC24).
    public var deliveredNotificationEventIDs: [String]?

    public init(
        schemaVersion: Int = AgentScheduleWire.archiveSchemaVersion,
        hostID: UUID,
        schedules: [AgentSchedule] = [],
        deliveredNotificationEventIDs: [String]? = nil
    ) {
        self.schemaVersion = schemaVersion
        self.hostID = hostID
        self.schedules = schedules
        self.deliveredNotificationEventIDs = deliveredNotificationEventIDs
    }
}

// MARK: - Create / Update Request Draft (Shared across UI, CLI, Orbie)

public enum AgentScheduleActionDraft: Codable, Equatable, Sendable {
    case sendAgentMessage(agentID: AgentID, text: String)
    case startWorkflow(
        definitionID: UUID,
        roomID: UUID,
        initialInputText: String = "",
        presetOptions: AgentWorkflowPresetOptions? = nil,
        roleBindings: [UUID: AgentWorkflowTarget] = [:],
        roleLaunchSpecs: [UUID: AgentWorkflowAgentLaunchSpec] = [:],
        authorizationDurationSeconds: Int = AgentScheduleWire.defaultAuthorizationDurationSeconds,
        notifyOnAgentCompletion: Bool? = nil,
        allowDirectoryMismatch: Bool? = nil,
        confirmedDirectoryFingerprint: String? = nil
    )
}

public struct AgentScheduleDraft: Codable, Equatable, Sendable {
    public var name: String
    public var enabled: Bool
    public var trigger: AgentScheduleTrigger
    public var action: AgentScheduleActionDraft
    public var busyPolicy: AgentScheduleBusyPolicy
    public var notifyOnCompletion: Bool
    public var notifyOnFailure: Bool

    public init(
        name: String,
        enabled: Bool = true,
        trigger: AgentScheduleTrigger,
        action: AgentScheduleActionDraft,
        busyPolicy: AgentScheduleBusyPolicy = .skip,
        notifyOnCompletion: Bool = false,
        notifyOnFailure: Bool = true
    ) {
        self.name = name
        self.enabled = enabled
        self.trigger = trigger
        self.action = action
        self.busyPolicy = busyPolicy
        self.notifyOnCompletion = notifyOnCompletion
        self.notifyOnFailure = notifyOnFailure
    }
}

// MARK: - Wire Commands & Responses

public struct ManageAgentSchedules: CommandSpec, Equatable {
    public typealias Response = CommandResponseMessage

    public enum Operation: Codable, Equatable, Sendable {
        case list
        case rooms
        case show(id: UUID)
        case history(id: UUID)
        case create(draft: AgentScheduleDraft)
        case update(id: UUID, expectedRevision: Int, draft: AgentScheduleDraft)
        case setEnabled(id: UUID, expectedRevision: Int, enabled: Bool, reconfirm: Bool = false)
        case delete(id: UUID, expectedRevision: Int)
        case runNow(id: UUID, expectedRevision: Int)

        public var isMutation: Bool {
            switch self {
            case .list, .rooms, .show, .history: false
            case .create, .update, .setEnabled, .delete, .runNow: true
            }
        }
    }

    public let version: Int
    public let expectedHostID: UUID?
    public let operation: Operation

    public init(
        _ operation: Operation,
        expectedHostID: UUID? = nil,
        version: Int = AgentScheduleWire.version
    ) {
        self.version = version
        self.expectedHostID = expectedHostID
        self.operation = operation
    }

    public var commandType: CommandType {
        .manageAgentSchedules(self)
    }

    public var maximumEncodedBytes: Int {
        AgentScheduleWire.maximumEncodedBytes
    }
}

public struct AgentScheduleResponse: Codable, Equatable, Sendable {
    public let version: Int
    public let hostID: UUID
    public let hostTimeZoneID: String
    public var schedules: [AgentScheduleSummary]?
    public var schedule: AgentSchedule?
    public var history: [AgentScheduleRunRecord]?
    public var runRecord: AgentScheduleRunRecord?
    public var rooms: [WorkspaceRoom]?

    public init(
        version: Int = AgentScheduleWire.version,
        hostID: UUID,
        hostTimeZoneID: String,
        schedules: [AgentScheduleSummary]? = nil,
        schedule: AgentSchedule? = nil,
        history: [AgentScheduleRunRecord]? = nil,
        runRecord: AgentScheduleRunRecord? = nil,
        rooms: [WorkspaceRoom]? = nil
    ) {
        self.version = version
        self.hostID = hostID
        self.hostTimeZoneID = hostTimeZoneID
        self.schedules = schedules
        self.schedule = schedule
        self.history = history
        self.runRecord = runRecord
        self.rooms = rooms
    }
}

public struct AgentScheduleNotificationTarget: Codable, Equatable, Sendable {
    public let hostID: UUID
    public let scheduleID: UUID
    public let fireID: UUID?

    public init(hostID: UUID, scheduleID: UUID, fireID: UUID? = nil) {
        self.hostID = hostID
        self.scheduleID = scheduleID
        self.fireID = fireID
    }

    public var userInfo: [String: String] {
        var info: [String: String] = [
            "scheduleHostID": hostID.uuidString,
            "scheduleID": scheduleID.uuidString,
        ]
        if let fireID {
            info["scheduleFireID"] = fireID.uuidString
        }
        return info
    }

    public init?(userInfo: [AnyHashable: Any]) {
        guard
            let host = userInfo["scheduleHostID"] as? String,
            let hostID = UUID(uuidString: host),
            let schedule = userInfo["scheduleID"] as? String,
            let scheduleID = UUID(uuidString: schedule) else {
            return nil
        }
        let fireID = (userInfo["scheduleFireID"] as? String).flatMap(UUID.init(uuidString:))
        self.init(hostID: hostID, scheduleID: scheduleID, fireID: fireID)
    }
}
