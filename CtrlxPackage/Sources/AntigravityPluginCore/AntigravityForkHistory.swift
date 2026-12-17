import CSQLite
import CtrlxPluginProtocol
import Foundation

/// agy 1.5 copies native steps on Fork, but starts a fresh public log. Each
/// branch owns only the steps between its own cut and the next descendant's.
enum AntigravityForkHistory {
    static let invalid = AgentHandoffExportError("Could not verify the inherited Antigravity history. Check the original conversation and its local history, then retry.")
    static let missing = AgentHandoffExportError("The Antigravity fork history is incomplete. Restore the original conversation logs before handing off.")

    struct Segment {
        let id: String
        let transcript: AntigravityVerifiedTranscript
        let range: Range<Int>
        let trajectory: String
        let database: Database
    }

    fileprivate struct Reference {
        let id: String
        let trajectory: String
        let end: Int

        init(_ data: Data) throws {
            // Native Fork only. The second field is the last *included* step.
            guard
                let fields = AntigravityNativeFields(data), fields.values[2] == nil,
                fields.integer(3) == 4, fields.integer(4) == 17, fields.integer(5) == 2,
                let id = fields.text(6), UUID(uuidString: id) != nil,
                let trajectory = fields.text(1), UUID(uuidString: trajectory) != nil else { throw invalid }
            // Protobuf can omit a zero scalar. The origin of every step on
            // both sides of the boundary is checked independently below.
            guard let index = fields.integers[2] == nil ? 0 : fields.integer(2), index < Int.max else { throw invalid }
            self.id = id.lowercased()
            self.trajectory = trajectory.lowercased()
            self.end = Int(index) + 1
        }
    }

    static func resolve(sessionID: String, verified: AntigravityVerifiedTranscript) throws -> [Segment] {
        guard let base = verified.baseRootPath else { return [] }
        // Foundation spells /private/var as /var on macOS. Resolve only
        // the trusted root so SQLite can reject links beneath it.
        guard let pointer = realpath(base, nil) else { throw invalid }
        defer { free(pointer) }
        let physicalBase = String(cString: pointer)
        let root = URL(fileURLWithPath: base).deletingLastPathComponent().path
        var id = sessionID
        var transcript = verified
        var expected: Reference?
        var chain: [Segment] = []
        var seen = Set<String>()
        var limit = Int.max
        while true {
            try Task.checkCancellation()
            let normalized = id.lowercased()
            guard
                seen.insert(normalized).inserted, seen.count <= 17,
                transcript.baseRootPath == base,
                transcript.transcriptPath == base + "/brain/\(normalized)/.system_generated/logs/transcript.jsonl" else { throw invalid }
            let database = try Database(path: physicalBase + "/conversations/\(normalized).db")
            let reference = try database.parent()
            if chain.isEmpty, reference == nil {
                // A missing parent row must not silently turn a suffix into a
                // complete transcript. An inherited step keeps its native owner.
                try database.checkFirstOwner(normalized, stepCount: transcript.stepCount)
                return []
            }
            guard
                let count = transcript.stepCount, count >= 0,
                count >= (expected?.end ?? 0), count >= (reference?.end ?? 0) else { throw invalid }
            let trajectory = try database.trajectory(for: normalized, stepCount: count)
            guard expected == nil || expected?.trajectory == trajectory else { throw invalid }
            limit = min(limit, Int(count))
            let lower = min(limit, reference?.end ?? 0)
            chain.append(Segment(id: id, transcript: transcript, range: lower..<limit, trajectory: trajectory, database: database))
            guard let reference else { break }
            limit = lower
            expected = reference
            id = reference.id
            do {
                transcript = try AntigravityContextExporter.verifyIdleAndLocateTranscript(geminiRoot: root, sessionID: id)
            } catch let error as AgentHandoffExportError {
                throw AgentHandoffExportError("The original Antigravity conversation is needed for this fork. \(error.message)")
            }
        }
        return chain.reversed()
    }

    /// Scoped to one synchronous export. Keep each database on a consistent
    /// read snapshot, including committed WAL pages.
    final class Database {
        let handle: OpaquePointer
        private let version: Int64

        init(path: String) throws {
            var info = stat()
            guard
                lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == getuid() else { throw invalid }
            var db: OpaquePointer?
            // As for the summary DB, macOS SQLite needs access to WAL shared
            // memory. Never create a database or issue queries before query_only.
            let status = sqlite3_open_v2(path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_NOFOLLOW, nil)
            guard let db else { throw invalid }
            do {
                guard
                    status == SQLITE_OK,
                    sqlite3_exec(db, "PRAGMA query_only=ON; PRAGMA trusted_schema=OFF; BEGIN", nil, nil, nil) == SQLITE_OK else { throw invalid }
                self.version = try Self.dataVersion(db)
                self.handle = db
            } catch {
                sqlite3_close(db)
                throw error
            }
        }

        deinit { sqlite3_close(handle) }

        private static func dataVersion(_ db: OpaquePointer) throws -> Int64 {
            var stmt: OpaquePointer?
            defer { sqlite3_finalize(stmt) }
            guard
                sqlite3_prepare_v2(db, "PRAGMA data_version", -1, &stmt, nil) == SQLITE_OK,
                sqlite3_step(stmt) == SQLITE_ROW else { throw invalid }
            return sqlite3_column_int64(stmt, 0)
        }

        func checkUnchanged() throws {
            guard
                sqlite3_exec(handle, "COMMIT", nil, nil, nil) == SQLITE_OK,
                try Self.dataVersion(handle) == version else { throw invalid }
        }

        func statement(_ sql: String) throws -> OpaquePointer {
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { throw invalid }
            return stmt
        }

        fileprivate func parent() throws -> Reference? {
            let stmt = try statement("SELECT idx,CASE WHEN length(data)<=4096 THEN data END FROM parent_references LIMIT 2")
            defer { sqlite3_finalize(stmt) }
            let result = sqlite3_step(stmt)
            if result == SQLITE_DONE {
                return nil
            }
            guard
                result == SQLITE_ROW, sqlite3_column_int64(stmt, 0) == 0,
                let data = blob(stmt, column: 1, limit: 4_096), sqlite3_step(stmt) == SQLITE_DONE else { throw invalid }
            return try Reference(data)
        }

        func checkFirstOwner(_ id: String, stepCount: Int64?) throws {
            let stmt = try statement("SELECT CASE WHEN length(metadata)<=4194304 THEN metadata END FROM steps WHERE idx=0")
            defer { sqlite3_finalize(stmt) }
            let result = sqlite3_step(stmt)
            if result == SQLITE_DONE, stepCount == 0 {
                return
            }
            guard
                result == SQLITE_ROW,
                let metadata = blob(stmt, column: 0), let origin = AntigravityNativeFields(metadata)?.message(20),
                origin.text(4)?.lowercased() == id else { throw invalid }
        }

        func trajectory(for id: String, stepCount: Int64) throws -> String {
            let stmt = try statement("SELECT trajectory_id,cascade_id,trajectory_type,source,(SELECT max(idx) FROM steps) FROM trajectory_meta LIMIT 2")
            defer { sqlite3_finalize(stmt) }
            guard
                sqlite3_step(stmt) == SQLITE_ROW, let raw = sqlite3_column_text(stmt, 0),
                let conversation = sqlite3_column_text(stmt, 1), String(cString: conversation).lowercased() == id,
                sqlite3_column_int64(stmt, 2) == 4, sqlite3_column_int64(stmt, 3) == 17,
                sqlite3_column_type(stmt, 4) == SQLITE_INTEGER, sqlite3_column_int64(stmt, 4) == stepCount - 1 else { throw invalid }
            let trajectory = String(cString: raw).lowercased()
            guard UUID(uuidString: trajectory) != nil, sqlite3_step(stmt) == SQLITE_DONE else { throw invalid }
            return trajectory
        }
    }

    private static func blob(_ statement: OpaquePointer, column: Int32, limit: Int = 4_194_304) -> Data? {
        let size = Int(sqlite3_column_bytes(statement, column))
        guard size > 0, size <= limit, let bytes = sqlite3_column_blob(statement, column) else { return nil }
        return Data(bytes: bytes, count: size)
    }

    /// Walk the active conversation's native steps in lockstep with the
    /// bounded portion of each public log. No raw payload is used as history.
    final class Cursor {
        private let segment: Segment
        private let source: Database
        private let rows: OpaquePointer
        private var next: Int

        init(segment: Segment, source: Database) throws {
            self.segment = segment
            self.source = source
            self.next = segment.range.lowerBound
            self.rows = try source.statement("""
            SELECT idx,step_type,status,step_format,
                   CASE WHEN length(metadata)<=4194304 THEN metadata END,
                   CASE WHEN step_type IN (14,15) AND length(step_payload)<=4194304 THEN step_payload END
            FROM steps WHERE idx>=\(segment.range.lowerBound) AND idx<\(segment.range.upperBound) ORDER BY idx
            """)
        }

        deinit { sqlite3_finalize(rows) }

        func includes(_ record: [String: Any], type: String, index: Int?, recovering: Bool, inExplicitTurn: Bool) throws -> Bool {
            guard let index, index >= 0, let count = segment.transcript.stepCount, index < count else { throw invalid }
            guard segment.range.contains(index) else { return false }
            try skipErrors(until: index)
            let step = try advance()
            let fields = record["truncated_fields"] as? [String] ?? []
            switch (step, type) {
            case (14, "USER_INPUT"):
                let source: UInt64? = switch record["source"] as? String {
                case "USER_EXPLICIT": 4
                case "USER_IMPLICIT": 3
                case "SYSTEM_SDK": 6
                default: nil
                }
                guard
                    sqlite3_column_int64(rows, 2) == 3, record["status"] as? String == "DONE",
                    let source, let data = blob(rows, column: 4),
                    AntigravityNativeFields(data)?.integer(3) == source else { throw invalid }
                if source == 4, !(recovering && fields.contains("content")) {
                    guard
                        let value = record["content"] as? String,
                        let payload = blob(rows, column: 5),
                        AntigravityNativeFields(payload)?.message(19)?.text(2) == AntigravityContextExporter.unwrapUserRequest(value) else { throw missing }
                }
            case (15, "PLANNER_RESPONSE"):
                let done = sqlite3_column_int64(rows, 2) == 3
                guard done == (record["status"] as? String == "DONE") else { throw invalid }
                if done, inExplicitTurn {
                    if recovering, fields.contains("content") || fields.contains("tool_calls") {
                        break
                    }
                    guard let payload = blob(rows, column: 5), let response = AntigravityNativeFields(payload)?.message(20) else { throw missing }
                    let calls = record["tool_calls"] as? [[String: Any]] ?? []
                    let native = response.values[7] ?? []
                    guard calls.count == native.count else { throw missing }
                    if calls.isEmpty {
                        guard (response.text(1) ?? "") == (record["content"] as? String ?? "") else { throw missing }
                    }
                    for (call, data) in zip(calls, native) {
                        guard
                            let name = call["name"] as? String, let tool = AntigravityNativeFields(data),
                            name == tool.text(2),
                            let arguments = (tool.text(3) ?? "{}").data(using: .utf8),
                            let nativeArguments = try? JSONSerialization.jsonObject(with: arguments) as? [String: Any],
                            NSDictionary(dictionary: nativeArguments).isEqual(to: AntigravityContextExporter.toolArguments(from: call)) else { throw invalid }
                    }
                }
            case (132, "GENERIC"),
                 (132, "TOOL_RESPONSE"),
                 (132, "COMMAND_OUTPUT"):
                switch sqlite3_column_int64(rows, 2) {
                case 3:
                    guard record["status"] as? String == "DONE" else { throw invalid }
                case 7:
                    guard let status = record["status"] as? String, status == "ERROR" || status == "FAILED" else { throw invalid }
                default: throw invalid
                }
            case (17, "ERROR_MESSAGE"),
                 (17, "ERROR"),
                 (101, "SYSTEM_MESSAGE"):
                break
            default: throw invalid
            }
            return true
        }

        func finish() throws {
            try skipErrors(until: segment.range.upperBound)
            guard sqlite3_step(rows) == SQLITE_DONE else { throw invalid }
        }

        private func skipErrors(until index: Int) throws {
            guard index >= next else { throw invalid }
            // agy can commit a terminal error without logging it in JSONL.
            while next < index {
                guard try advance() == 17, sqlite3_column_int64(rows, 2) == 3 else { throw missing }
            }
        }

        private func advance() throws -> Int64 {
            try Task.checkCancellation()
            guard
                sqlite3_step(rows) == SQLITE_ROW, sqlite3_column_int64(rows, 0) == next,
                sqlite3_column_int64(rows, 3) == 0, let data = blob(rows, column: 4),
                let origin = AntigravityNativeFields(data)?.message(20),
                origin.text(1)?.lowercased() == segment.trajectory,
                origin.text(4)?.lowercased() == segment.id.lowercased(),
                (origin.integers[2] == nil ? 0 : origin.integer(2)) == UInt64(next) else { throw invalid }
            if segment.database !== source {
                try verifyCopy(index: Int64(next))
            }
            next += 1
            return sqlite3_column_int64(rows, 1)
        }

        /// steps.idx is the INTEGER PRIMARY KEY. Compare the two blobs in
        /// bounded chunks even when the native step contains binary attachments.
        private func verifyCopy(index: Int64) throws {
            var parent: OpaquePointer?
            var child: OpaquePointer?
            defer {
                sqlite3_blob_close(parent)
                sqlite3_blob_close(child)
            }
            guard
                sqlite3_blob_open(segment.database.handle, "main", "steps", "step_payload", index, 0, &parent) == SQLITE_OK,
                sqlite3_blob_open(source.handle, "main", "steps", "step_payload", index, 0, &child) == SQLITE_OK else { throw invalid }
            let size = sqlite3_blob_bytes(child)
            guard size > 0, size == sqlite3_blob_bytes(parent) else { throw invalid }
            var a = [UInt8](repeating: 0, count: min(Int(size), 65_536))
            var b = a
            var offset: Int32 = 0
            while offset < size {
                try Task.checkCancellation()
                let length = min(Int32(a.count), size - offset)
                guard
                    sqlite3_blob_read(parent, &a, length, offset) == SQLITE_OK,
                    sqlite3_blob_read(child, &b, length, offset) == SQLITE_OK, a == b else { throw invalid }
                offset += length
            }
        }
    }
}
