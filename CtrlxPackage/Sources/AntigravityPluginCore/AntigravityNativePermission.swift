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
    var isInconclusiveAutoReview: @Sendable (AntigravityNativePermissionContext, [String]) async -> Bool = { _, _ in false }
    var isSettled: @Sendable (AntigravityNativePermissionContext) async -> Bool = { _ in false }
}

extension AntigravityNativePermissionClient: DependencyKey {
    static let testValue = Self(isInconclusiveAutoReview: { _, _ in false }, isSettled: { _ in false })
    static let liveValue = Self(isInconclusiveAutoReview: { context, lines in
        guard let payload = readStep(context, solePendingPermission: true) else { return false }
        return AntigravityNativePermission.isInconclusiveAutoReview(payload, context: context, lines: lines)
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
    static let inconclusiveReason = "the auto-run safety check did not reach a decision"

    static func status(_ data: Data) -> UInt64? {
        Fields(data)?.integer(4)
    }

    static func isSettled(_ data: Data, context: AntigravityNativePermissionContext) -> Bool {
        guard let step = matchingStep(data, context: context) else { return false }
        return step.integer(4).map { [3, 7].contains($0) } == true || step.message(147)?.values[2] != nil
    }

    private static func matchingStep(_ data: Data, context: AntigravityNativePermissionContext) -> Fields? {
        guard
            let step = Fields(data), step.integer(1) == 132,
            let metadata = step.message(5), let call = metadata.message(4),
            call.text(1) == context.callID, call.text(2) == context.tool,
            let origin = metadata.message(20), origin.integer(2) == UInt64(context.step), origin.text(4) == context.conversationID else { return nil }
        return step
    }

    /// agy 1.5 native step format 0. Unknown schemas remain manual. Use the
    /// persisted cause (5), not terminal text: Ask rules (1), review defaults
    /// (2) and force-ask hooks (6) must keep their native policy.
    static func isInconclusiveAutoReview(_ data: Data, context: AntigravityNativePermissionContext, lines: [String]) -> Bool {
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
            prompt.message(6)?.integer(1) == 5, prompt.text(4) == inconclusiveReason,
            let decisions = metadata.values[34], decisions.count == 2,
            let first = Fields(decisions[0]), first.text(4) == "auto_approve",
            let last = Fields(decisions[1]), last.text(4) == "ask", last.text(5) == inconclusiveReason else { return false }
        return matchesCommand(command, lines: lines)
    }

    /// Match the complete visible command, allowing native display wrapping only.
    /// Multiline/control-character commands and truncated previews stay manual.
    static func matchesCommand(_ command: String, lines: [String]) -> Bool {
        // capture-pane -N retains terminal padding; keep all interior whitespace.
        let lines = lines.map { String($0.reversed().drop(while: { $0 == " " }).reversed()) }
        guard
            !command.isEmpty, command.unicodeScalars.allSatisfy({ $0.value >= 32 && $0.value != 127 }),
            let marker = lines.lastIndex(where: { $0 == "Requesting permission for:" }),
            lines[..<marker].last(where: { !$0.isEmpty }) == "Reason: " + inconclusiveReason,
            let end = lines[(marker + 1)...].firstIndex(where: { $0 == "Run this command?" }) else { return false }
        var body = Array(lines[(marker + 1)..<end])
        while body.first == "" {
            body.removeFirst()
        }
        while body.last == "" {
            body.removeLast()
        }
        guard !body.isEmpty else { return false }
        var remaining = command[...]
        for (index, line) in body.enumerated() {
            let text = line.hasPrefix("  ") ? String(line.dropFirst(2)) : line
            guard !text.isEmpty, remaining.hasPrefix(text) else { return false }
            remaining = remaining.dropFirst(text.count)
            if index < body.count - 1, remaining.first == " ", !remaining.hasPrefix("  ") {
                remaining = remaining.dropFirst()
            }
        }
        return remaining.isEmpty
    }

    private struct Fields {
        var values: [Int: [Data]] = [:]
        var integers: [Int: [UInt64]] = [:]

        init?(_ data: Data) {
            guard data.count <= 4_194_304 else { return nil }
            let bytes = Array(data)
            var index = 0
            func varint() -> UInt64? {
                var value: UInt64 = 0
                for shift in stride(from: 0, through: 63, by: 7) {
                    guard index < bytes.count else { return nil }
                    let byte = bytes[index]
                    index += 1
                    guard shift < 63 || byte <= 1 else { return nil }
                    value |= UInt64(byte & 127) << shift
                    if byte < 128 {
                        return value
                    }
                }
                return nil
            }
            while index < bytes.count {
                guard let tag = varint(), tag >> 3 > 0, tag >> 3 <= 536_870_911 else { return nil }
                let field = Int(tag >> 3)
                switch tag & 7 {
                case 0:
                    guard let value = varint() else { return nil }
                    integers[field, default: []].append(value)
                case 2:
                    guard let count = varint(), count <= UInt64(bytes.count - index) else { return nil }
                    let end = index + Int(count)
                    values[field, default: []].append(Data(bytes[index..<end]))
                    index = end
                case 1,
                     5:
                    let count = tag & 7 == 1 ? 8 : 4
                    guard count <= bytes.count - index else { return nil }
                    index += count
                default: return nil
                }
            }
        }

        func single(_ field: Int) -> Data? {
            guard let values = values[field], values.count == 1 else { return nil }
            return values[0]
        }

        func integer(_ field: Int) -> UInt64? {
            guard let values = integers[field], values.count == 1 else { return nil }
            return values[0]
        }

        func message(_ field: Int) -> Self? {
            single(field).flatMap(Self.init)
        }

        func text(_ field: Int) -> String? {
            single(field).flatMap { String(data: $0, encoding: .utf8) }
        }
    }
}
