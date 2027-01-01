import CSQLite
import Darwin
import Dependencies
import DependenciesMacros
import Foundation

struct AntigravityNativePermissionContext: Sendable {
    let database: URL
    let conversationID: String
    let callID: String
    let step: Int64
    let tool: String

    init?(payload: [String: Any], callID: String, tool: String = "run_command") {
        guard
            let id = payload["conversationId"] as? String, UUID(uuidString: id) != nil,
            let path = payload["artifactDirectoryPath"] as? String, path.hasPrefix("/"),
            let step = payload["stepIdx"] as? Int, step >= 0 else { return nil }
        let artifact = URL(fileURLWithPath: path).standardizedFileURL
        guard artifact.lastPathComponent == id, artifact.deletingLastPathComponent().lastPathComponent == "brain" else { return nil }
        self.database = artifact.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("conversations/\(id).db")
        self.conversationID = id
        self.callID = callID
        self.step = Int64(step)
        self.tool = tool
    }
}

enum AntigravityNativePromptMatch: Sendable, Equatable {
    case matched
    case mismatched
    case unverifiable
}

enum AntigravityNativeStepState: Sendable, Equatable {
    case settled
    case pending(generation: Int, visiblePrompt: AntigravityNativePromptMatch)
}

struct AntigravityNativePermissionInspection: Sendable, Equatable {
    let stepState: AntigravityNativeStepState?
    let isAutoReview: Bool
}

@DependencyClient
struct AntigravityNativePermissionClient: Sendable {
    var isAutoReview: @Sendable (AntigravityNativePermissionContext, [String]) async -> Bool = { _, _ in false }
    var isSettled: @Sendable (AntigravityNativePermissionContext) async -> Bool = { _ in false }
    var stepState: @Sendable (AntigravityNativePermissionContext, [String]) async -> AntigravityNativeStepState? = { _, _ in nil }
    /// Optional single-open read returning both step state and auto-review
    /// eligibility without holding a WAL connection open across calls.
    var inspect: (@Sendable (AntigravityNativePermissionContext, [String]) async -> AntigravityNativePermissionInspection)?
}

extension AntigravityNativePermissionClient: DependencyKey {
    static let testValue = Self(isAutoReview: { _, _ in false }, isSettled: { _ in false }, stepState: { _, _ in nil }, inspect: nil)
    static let liveValue: Self = liveMeasured(onOpen: nil)

    /// Opens `conversations/<id>.db` for a single read and closes it before returning
    /// so WAL-mode `SQLITE_LOCK_SHARED` never blocks Antigravity's exclusive locks.
    static func liveMeasured(onOpen: (@Sendable () -> Void)?) -> Self {
        Self(
            isAutoReview: { context, lines in
                guard let read = readStep(context, includePendingCount: true, onOpen: onOpen), read.solePendingPermission else { return false }
                return AntigravityNativePermission.isAutoReview(read.payload, context: context, lines: lines)
            },
            isSettled: { context in
                guard let read = readStep(context, includePendingCount: false, onOpen: onOpen) else { return false }
                return AntigravityNativePermission.isSettled(read.payload, context: context)
            },
            stepState: { context, lines in
                guard let read = readStep(context, includePendingCount: false, onOpen: onOpen) else { return nil }
                return AntigravityNativePermission.stepState(read.payload, context: context, lines: lines)
            },
            inspect: { context, lines in
                guard let read = readStep(context, includePendingCount: true, onOpen: onOpen) else {
                    return AntigravityNativePermissionInspection(stepState: nil, isAutoReview: false)
                }
                let state = AntigravityNativePermission.stepState(read.payload, context: context, lines: lines)
                let autoReview = read.solePendingPermission
                    && AntigravityNativePermission.isAutoReview(read.payload, context: context, lines: lines)
                return AntigravityNativePermissionInspection(stepState: state, isAutoReview: autoReview)
            }
        )
    }

    private struct StepReadResult {
        let payload: Data
        let solePendingPermission: Bool
    }

    private static func readStep(
        _ context: AntigravityNativePermissionContext,
        includePendingCount: Bool,
        onOpen: (@Sendable () -> Void)?
    ) -> StepReadResult? {
        var info = stat()
        guard stat(context.database.path, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else { return nil }
        onOpen?()
        var database: OpaquePointer?
        // As with native state reads, SQLite needs WAL shared-memory access.
        // Open an existing database and prohibit writes before querying it, then
        // close immediately on return so WAL shared locks never outlive the read.
        guard sqlite3_open_v2(context.database.path, &database, SQLITE_OPEN_READWRITE | SQLITE_OPEN_NOMUTEX, nil) == SQLITE_OK, let database else {
            if let database {
                sqlite3_close(database)
            }
            return nil
        }
        defer { sqlite3_close(database) }
        _ = sqlite3_busy_timeout(database, 250)
        guard sqlite3_exec(database, "PRAGMA query_only=ON", nil, nil, nil) == SQLITE_OK else { return nil }
        var statement: OpaquePointer?
        let pendingColumn = includePendingCount ? ", (SELECT count(*) FROM steps WHERE step_type=132 AND status=9)" : ""
        let query = "SELECT status,step_payload\(pendingColumn) FROM steps WHERE idx=? AND step_type=132 AND step_format=0 AND length(step_payload)<=4194304"
        guard sqlite3_prepare_v2(database, query, -1, &statement, nil) == SQLITE_OK, let statement else { return nil }
        defer { sqlite3_finalize(statement) }
        guard
            sqlite3_bind_int64(statement, 1, context.step) == SQLITE_OK,
            sqlite3_step(statement) == SQLITE_ROW,
            let bytes = sqlite3_column_blob(statement, 1) else { return nil }
        let payload = Data(bytes: bytes, count: Int(sqlite3_column_bytes(statement, 1)))
        guard let status = UInt64(exactly: sqlite3_column_int64(statement, 0)), AntigravityNativePermission.status(payload) == status else { return nil }
        let solePending = includePendingCount ? sqlite3_column_int64(statement, 2) == 1 : false
        return StepReadResult(payload: payload, solePendingPermission: solePending)
    }
}

enum AntigravityNativePermission {
    static func status(_ data: Data) -> UInt64? {
        AntigravityNativeFields(data)?.integer(4)
    }

    static func isSettled(_ data: Data, context: AntigravityNativePermissionContext) -> Bool {
        guard let step = matchingStep(data, context: context) else { return false }
        // An interrupted tool can persist CANCELED (6) without PostToolUse or Stop.
        if step.integer(4).map({ [3, 6, 7].contains($0) }) == true {
            return true
        }
        guard step.values[56] == nil, let completed = step.values[147], !completed.isEmpty else { return false }
        return completed.allSatisfy { AntigravityNativeFields($0)?.values[2] != nil }
    }

    /// Evaluates settled state, 0-based interaction generation (count of answered `147` entries),
    /// and whether the active native pending prompt matches the currently visible terminal lines
    /// from one atomic step snapshot. Returns `nil` when non-matching, non-waiting, or unreadable.
    static func stepState(_ data: Data, context: AntigravityNativePermissionContext, lines: [String]) -> AntigravityNativeStepState? {
        if isSettled(data, context: context) {
            return .settled
        }
        guard let step = matchingStep(data, context: context), step.integer(4) == 9 else { return nil }
        let completed = step.values[147] ?? []
        var answered = 0
        var unansweredLegacy: [Data] = []
        for entry in completed {
            guard let fields = AntigravityNativeFields(entry) else { return nil }
            if fields.values[2] != nil {
                answered += 1
            } else {
                unansweredLegacy.append(entry)
            }
        }
        guard step.values[56] != nil || !unansweredLegacy.isEmpty else { return nil }
        let visiblePrompt = visiblePromptMatch(
            in: step,
            unansweredLegacy: unansweredLegacy,
            context: context,
            lines: lines
        )
        return .pending(generation: answered, visiblePrompt: visiblePrompt)
    }

    private static func visiblePromptMatch(
        in step: AntigravityNativeFields,
        unansweredLegacy: [Data],
        context: AntigravityNativePermissionContext,
        lines: [String]
    ) -> AntigravityNativePromptMatch {
        guard !lines.isEmpty, context.tool == "run_command" else { return .unverifiable }
        let prompt: AntigravityNativeFields
        if step.values[56] != nil {
            guard
                unansweredLegacy.isEmpty,
                let interaction = step.message(56),
                let active = permissionPrompt(in: interaction) else { return .unverifiable }
            prompt = active
        } else {
            guard
                unansweredLegacy.count == 1,
                let confirmation = AntigravityNativeFields(unansweredLegacy[0]),
                confirmation.values[2] == nil,
                let interaction = confirmation.message(1),
                let active = permissionPrompt(in: interaction) else { return .unverifiable }
            prompt = active
        }
        guard
            let resource = prompt.message(1),
            resource.text(1) == "command",
            let command = resource.text(2), !command.isEmpty else { return .unverifiable }
        let trimmed = lines.map { String($0.reversed().drop(while: { $0 == " " }).reversed()) }
        guard
            let marker = trimmed.lastIndex(where: { $0 == "Requesting permission for:" }),
            let end = trimmed[(marker + 1)...].firstIndex(where: { $0 == "Run this command?" }) else { return .unverifiable }

        let commandSection = Array(trimmed[(marker + 1)..<end])
        let activeCommandLines: [String] = if let fullMarker = commandSection.lastIndex(where: { $0 == "Full command:" }) {
            Array(commandSection[(fullMarker + 1)...])
        } else {
            commandSection
        }
        let commandMatch: AntigravityNativePromptMatch = if !command.unicodeScalars.allSatisfy({ $0.value >= 32 && $0.value != 127 }) {
            .unverifiable
        } else if matchesCommandSection(command, lines: commandSection) {
            .matched
        } else if activeCommandLines.contains(where: { $0.contains("…") }) {
            .unverifiable
        } else {
            .mismatched
        }

        let reason = prompt.text(4).flatMap { $0.isEmpty ? nil : $0 }
        let reasonMatch: AntigravityNativePromptMatch
        if let reason {
            if !reason.unicodeScalars.allSatisfy({ $0.value >= 32 && $0.value != 127 }) {
                reasonMatch = .unverifiable
            } else if let reasonStart = trimmed[..<marker].lastIndex(where: { $0.hasPrefix("Reason: ") }) {
                let reasonLines = Array(trimmed[reasonStart..<marker])
                if matchesReason(reason, lines: reasonLines) {
                    reasonMatch = .matched
                } else if reasonLines.contains(where: { $0.contains("…") }) {
                    reasonMatch = .unverifiable
                } else {
                    reasonMatch = .mismatched
                }
            } else {
                reasonMatch = .mismatched
            }
        } else {
            // A reasonless native prompt must not match a stale terminal frame displaying a prior Reason block.
            var hasPriorReason = false
            var headerIndex = marker - 1
            while headerIndex >= 0, !trimmed[headerIndex].isEmpty {
                if trimmed[headerIndex].hasPrefix("Reason: ") {
                    hasPriorReason = true
                    break
                }
                headerIndex -= 1
            }
            reasonMatch = hasPriorReason ? .mismatched : .matched
        }

        if commandMatch == .mismatched || reasonMatch == .mismatched {
            return .mismatched
        }
        if commandMatch == .matched, reasonMatch == .matched {
            return .matched
        }
        return .unverifiable
    }

    private static func matchingStep(_ data: Data, context: AntigravityNativePermissionContext) -> AntigravityNativeFields? {
        guard
            let step = AntigravityNativeFields(data), step.integer(1) == 132,
            let metadata = step.message(5), let call = metadata.message(4),
            call.text(1) == context.callID, call.text(2) == context.tool,
            let origin = metadata.message(20), origin.integer(2) == UInt64(context.step), origin.text(4) == context.conversationID else { return nil }
        return step
    }

    /// Native step format 0: cause 5 is the auto-review after a hook approval.
    /// Ask rules (1), review defaults (2), force-ask hooks (6) and unknown causes
    /// keep their native policy regardless of the displayed reason.
    static func isAutoReview(_ data: Data, context: AntigravityNativePermissionContext, lines: [String]) -> Bool {
        guard
            context.tool == "run_command", let step = matchingStep(data, context: context), step.integer(4) == 9,
            let metadata = step.message(5), let call = metadata.message(4),
            call.text(1) == context.callID, call.text(2) == "run_command",
            let arguments = call.single(3),
            let args = try? JSONSerialization.jsonObject(with: arguments) as? [String: Any],
            let command = args["CommandLine"] as? String, !command.isEmpty,
            let origin = metadata.message(20), origin.integer(2) == UInt64(context.step), origin.text(4) == context.conversationID,
            let prompt = pendingCommandPrompt(in: step), let resource = prompt.message(1),
            resource.text(1) == "command", resource.text(2) == command,
            prompt.message(6)?.integer(1) == 5, let reason = prompt.text(4), !reason.isEmpty,
            let decisions = metadata.values[34], decisions.count == 2,
            let first = AntigravityNativeFields(decisions[0]), first.text(4) == "auto_approve",
            let last = AntigravityNativeFields(decisions[1]), last.text(4) == "ask", last.text(5) == reason else { return false }
        return matchesCommand(command, reason: reason, lines: lines)
    }

    /// Native step format 0 stores live pending interactions in `requested_interaction` (56),
    /// while legacy records/fixtures store an unanswered `completed_interactions` entry (147, no response 2).
    /// Ambiguous records carrying both fields, repeated pending fields, or conflicting `oneof` interaction
    /// fields stay manual.
    private static func pendingCommandPrompt(in step: AntigravityNativeFields) -> AntigravityNativeFields? {
        if step.values[56] != nil {
            guard step.values[147] == nil, let interaction = step.message(56) else { return nil }
            return permissionPrompt(in: interaction)
        }
        guard let confirmation = step.message(147), confirmation.values[2] == nil, let interaction = confirmation.message(1) else { return nil }
        return permissionPrompt(in: interaction)
    }

    private static func permissionPrompt(in interaction: AntigravityNativeFields) -> AntigravityNativeFields? {
        guard interaction.fieldCount == 1 else { return nil }
        return interaction.message(21)
    }

    /// Match the complete visible command, allowing native display wrapping only.
    /// Multiline/control-character commands and truncated previews stay manual.
    static func matchesCommand(_ command: String, reason: String, lines: [String]) -> Bool {
        // capture-pane -N retains terminal padding; keep all interior whitespace.
        let lines = lines.map { String($0.reversed().drop(while: { $0 == " " }).reversed()) }
        guard
            !reason.isEmpty,
            let marker = lines.lastIndex(where: { $0 == "Requesting permission for:" }),
            let reasonStart = lines[..<marker].lastIndex(where: { $0.hasPrefix("Reason: ") }),
            matchesReason(reason, lines: Array(lines[reasonStart..<marker])),
            let end = lines[(marker + 1)...].firstIndex(where: { $0 == "Run this command?" }) else { return false }
        return matchesCommandSection(command, lines: Array(lines[(marker + 1)..<end]))
    }

    private static func matchesReason(_ reason: String, lines: [String]) -> Bool {
        // agy 1.6 indents wrapped Reason continuation lines with 8 spaces under "Reason: ".
        ["", "        "].contains {
            matchesWrappedText("Reason: " + reason, lines: lines, firstLineIndentation: "", continuationIndentation: $0)
        }
    }

    private static func matchesCommandSection(_ command: String, lines: [String]) -> Bool {
        if matchesCommandLines(command, lines: lines) {
            return true
        }
        // agy 1.6 splits abbreviated previews from the complete command with a "Full command:" header.
        guard
            let fullMarker = lines.lastIndex(where: { $0 == "Full command:" }),
            lines[..<fullMarker].contains(where: { !$0.isEmpty }) else { return false }
        return matchesCommandLines(command, lines: Array(lines[(fullMarker + 1)...]))
    }

    private static func matchesCommandLines(_ command: String, lines: [String]) -> Bool {
        // agy 1.5 indents command lines with 2 spaces; agy 1.6 indents with 3 spaces.
        ["  ", "   "].contains {
            matchesWrappedText(command, lines: lines, firstLineIndentation: $0, continuationIndentation: $0)
        }
    }

    private static func matchesWrappedText(
        _ expected: String,
        lines: [String],
        firstLineIndentation: String,
        continuationIndentation: String
    ) -> Bool {
        guard !expected.isEmpty, expected.unicodeScalars.allSatisfy({ $0.value >= 32 && $0.value != 127 }) else { return false }
        var body = lines
        while body.first == "" {
            body.removeFirst()
        }
        while body.last == "" {
            body.removeLast()
        }
        guard !body.isEmpty else { return false }
        let content = body.enumerated().map { index, line in
            let indentation = index == 0 ? firstLineIndentation : continuationIndentation
            return line.hasPrefix(indentation) ? String(line.dropFirst(indentation.count)) : line
        }
        var remaining = expected[...]
        for (index, text) in content.enumerated() {
            guard !text.isEmpty, remaining.hasPrefix(text) else { return false }
            remaining = remaining.dropFirst(text.count)
            if index < content.count - 1, remaining.first == " ", !remaining.hasPrefix("  "), !content[index + 1].hasPrefix(" ") {
                remaining = remaining.dropFirst()
            }
        }
        return remaining.isEmpty
    }
}
