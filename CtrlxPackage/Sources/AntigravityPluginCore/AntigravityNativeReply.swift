import CSQLite
import CtrlxNetworking
import CtrlxPluginProtocol
import Dependencies
import DependenciesMacros
import Foundation

@DependencyClient
struct AntigravityNativeReplyClient: Sendable {
    var read: @Sendable (_ conversationID: String, _ nativeTurnID: String, _ path: String) async throws -> AntigravityNativeReplySnapshot?
}

struct AntigravityNativeReplySnapshot: Sendable {
    let answer: String?
    let idle: Bool
    let isLatestTurn: Bool
}

extension AntigravityNativeReplyClient: DependencyKey {
    static let liveValue = Self(read: { id, turn, path in try AntigravityNativeReplyReader.read(id: id, turn: turn, path: path) })
}

extension AntigravityPluginCore: AgentNativeReplyVerifying {
    public func recoverNativeReply(conversationID: String, nativeTurnID: String, transcriptPath: String) async throws -> AgentWorkflowTranscriptOutcome? {
        @Dependency(AntigravityNativeReplyClient.self) var native
        guard let snapshot = try await native.read(conversationID, nativeTurnID, transcriptPath), snapshot.idle else { return nil }
        if snapshot.isLatestTurn {
            let panes = await host?.agentPanesIfAvailable() ?? []
            for pane in panes {
                guard
                    let host, let origin = await host.eventOrigin(paneID: pane), origin.conversationID == conversationID,
                    let lines = await host.terminalSnapshot(paneID: pane), Self.isInterrupted(lines) else { continue }
                return .interrupted("The native Antigravity turn was interrupted.")
            }
        }
        if let answer = snapshot.answer, !answer.isEmpty {
            return .succeeded(answer)
        }
        if !snapshot.isLatestTurn {
            return .interrupted("This Antigravity turn was continued by a later input before its final answer could be verified. Its message was not sent again.")
        }
        return nil
    }

    static func isInterrupted(_ lines: [String]) -> Bool {
        let nonempty = lines.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        guard let prompt = nonempty.lastIndex(of: ">"), prompt >= 2 else { return false }
        return nonempty[prompt - 1].allSatisfy { $0 == "─" }
            && nonempty[prompt - 2].hasPrefix("⎿  Interrupted · What should Antigravity CLI do instead?")
    }
}

/// The summary becomes fully idle only after native Stop-hook continuation
/// decisions. A newer explicit input closes the requested turn's span; its
/// answer must still come from that span within a stable, fully idle snapshot.
enum AntigravityNativeReplyReader {
    static func read(id: String, turn: String, path: String) throws -> AntigravityNativeReplySnapshot? {
        guard UUID(uuidString: id) != nil else { return nil }
        let file = URL(fileURLWithPath: path).resolvingSymlinksInPath()
        let logs = file.deletingLastPathComponent(), system = logs.deletingLastPathComponent(), artifact = system.deletingLastPathComponent()
        guard
            ["transcript.jsonl", "transcript_full.jsonl"].contains(file.lastPathComponent), logs.lastPathComponent == "logs", system.lastPathComponent == ".system_generated", artifact.lastPathComponent == id,
            artifact.deletingLastPathComponent().lastPathComponent == "brain" else { return nil }
        let database = artifact.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("conversation_summaries.db")
        var connection: OpaquePointer?
        guard sqlite3_open_v2(database.path, &connection, SQLITE_OPEN_READWRITE | SQLITE_OPEN_NOMUTEX, nil) == SQLITE_OK, let connection else {
            if let connection {
                sqlite3_close(connection)
            }
            return nil
        }
        defer { sqlite3_close(connection) }
        guard sqlite3_exec(connection, "PRAGMA query_only=ON", nil, nil, nil) == SQLITE_OK else { return nil }
        func summary() -> String? {
            var statement: OpaquePointer?
            guard sqlite3_prepare_v2(connection, "SELECT status,not_fully_idle,step_count,last_modified_time FROM conversation_summaries WHERE conversation_id=?", -1, &statement, nil) == SQLITE_OK, let statement else { return nil }
            return id.withCString { pointer in
                defer { sqlite3_finalize(statement) }
                guard
                    sqlite3_bind_text(statement, 1, pointer, -1, nil) == SQLITE_OK, sqlite3_step(statement) == SQLITE_ROW,
                    let status = sqlite3_column_text(statement, 0), String(cString: status) == "CASCADE_RUN_STATUS_IDLE", sqlite3_column_int(statement, 1) == 0,
                    let revision = sqlite3_column_text(statement, 3) else { return nil }
                return "\(sqlite3_column_int64(statement, 2)):\(String(cString: revision))"
            }
        }
        guard let before = summary(), let count = Int(before.prefix(while: { $0 != ":" })) else { return nil }
        let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
        let source = try FileHandle(forReadingFrom: file)
        defer { try? source.close() }
        let end = try source.seekToEnd()
        try source.seek(toOffset: end > 2_097_152 ? end - 2_097_152 : 0)
        let data = try source.read(upToCount: 2_097_153) ?? Data()
        guard data.count <= 2_097_152, data.last == 10 else { return nil }
        let lines = data.split(separator: 10)
        var found = false, answer: String?, tail = -1
        var atTurnEnd = true, isLatestTurn = true
        for line in lines.reversed() {
            guard let row = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any], let step = row["step_index"] as? Int else { continue }
            if tail == -1 {
                tail = step
            }
            if row["type"] as? String == "USER_INPUT", row["source"] as? String != "SYSTEM_SDK" {
                guard row["source"] as? String == "USER_EXPLICIT" else { return nil }
                if turn == "step-\(step)" {
                    found = true
                    break
                }
                answer = nil
                atTurnEnd = true
                isLatestTurn = false
            } else if atTurnEnd {
                atTurnEnd = false
                if row["type"] as? String == "PLANNER_RESPONSE", row["status"] as? String == "DONE", (row["tool_calls"] as? [Any] ?? []).isEmpty {
                    answer = row["content"] as? String
                }
            }
        }
        guard
            found, tail + 1 == count, before == summary(),
            try (FileManager.default.attributesOfItem(atPath: file.path) as NSDictionary).isEqual(to: attributes) else { return nil }
        return .init(answer: answer, idle: true, isLatestTurn: isLatestTurn)
    }
}
