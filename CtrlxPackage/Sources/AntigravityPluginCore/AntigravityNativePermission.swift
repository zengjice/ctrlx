import CSQLite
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

@DependencyClient
struct AntigravityNativePermissionClient: Sendable {
    var isAutoReview: @Sendable (AntigravityNativePermissionContext, [String]) async -> Bool = { _, _ in false }
    var isSettled: @Sendable (AntigravityNativePermissionContext) async -> Bool = { _ in false }
}

extension AntigravityNativePermissionClient: DependencyKey {
    static let testValue = Self(isAutoReview: { _, _ in false }, isSettled: { _ in false })
    static let liveValue = Self(isAutoReview: { context, lines in
        guard let payload = readStep(context, solePendingPermission: true) else { return false }
        return AntigravityNativePermission.isAutoReview(payload, context: context, lines: lines)
    }, isSettled: { context in
        guard let payload = readStep(context) else { return false }
        return AntigravityNativePermission.isSettled(payload, context: context)
    })

    private static func readStep(_ context: AntigravityNativePermissionContext, solePendingPermission: Bool = false) -> Data? {
        var database: OpaquePointer?
        // As with native state reads, SQLite needs WAL shared-memory access.
        // Open an existing database and prohibit writes before querying it.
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
        let query = "SELECT status,step_payload FROM steps WHERE idx=? AND step_type=132 AND step_format=0 AND length(step_payload)<=4194304"
            + (solePendingPermission ? " AND (SELECT count(*) FROM steps WHERE step_type=132 AND status=9)=1" : "")
        guard sqlite3_prepare_v2(database, query, -1, &statement, nil) == SQLITE_OK, let statement else { return nil }
        defer { sqlite3_finalize(statement) }
        guard
            sqlite3_bind_int64(statement, 1, context.step) == SQLITE_OK,
            sqlite3_step(statement) == SQLITE_ROW,
            let bytes = sqlite3_column_blob(statement, 1) else { return nil }
        let payload = Data(bytes: bytes, count: Int(sqlite3_column_bytes(statement, 1)))
        guard let status = UInt64(exactly: sqlite3_column_int64(statement, 0)), AntigravityNativePermission.status(payload) == status else { return nil }
        return payload
    }
}

enum AntigravityNativePermission {
    static func status(_ data: Data) -> UInt64? {
        AntigravityNativeFields(data)?.integer(4)
    }

    static func isSettled(_ data: Data, context: AntigravityNativePermissionContext) -> Bool {
        guard let step = matchingStep(data, context: context) else { return false }
        // An interrupted tool can persist CANCELED (6) without PostToolUse or Stop.
        return step.integer(4).map { [3, 6, 7].contains($0) } == true || step.message(147)?.values[2] != nil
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
            let confirmation = step.message(147), confirmation.values[2] == nil,
            let prompt = confirmation.message(1)?.message(21), let resource = prompt.message(1),
            resource.text(1) == "command", resource.text(2) == command,
            prompt.message(6)?.integer(1) == 5, let reason = prompt.text(4), !reason.isEmpty,
            let decisions = metadata.values[34], decisions.count == 2,
            let first = AntigravityNativeFields(decisions[0]), first.text(4) == "auto_approve",
            let last = AntigravityNativeFields(decisions[1]), last.text(4) == "ask", last.text(5) == reason else { return false }
        return matchesCommand(command, reason: reason, lines: lines)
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
