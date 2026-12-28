import CSQLite
import CtrlxNetworking
import CtrlxPluginProtocol
import Darwin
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
    let latestReply: AgentNativeLatestReply?
    let supersededAnswers: Set<String>
    let endedWithError: Bool

    init(
        answer: String?,
        idle: Bool,
        isLatestTurn: Bool,
        latestReply: AgentNativeLatestReply? = nil,
        supersededAnswers: Set<String> = [],
        endedWithError: Bool = false
    ) {
        self.answer = answer
        self.idle = idle
        self.isLatestTurn = isLatestTurn
        self.latestReply = latestReply
        self.supersededAnswers = supersededAnswers
        self.endedWithError = endedWithError
    }
}

extension AntigravityNativeReplyClient: DependencyKey {
    static let liveValue = Self(read: { id, turn, path in try AntigravityNativeReplyReader.read(id: id, turn: turn, path: path) })
    static let testValue = Self(read: { _, _, _ in nil })
}

extension AntigravityPluginCore: AgentNativeReplyVerifying {
    public func recoverNativeReply(conversationID: String, nativeTurnID: String, transcriptPath: String) async throws -> AgentWorkflowTranscriptOutcome? {
        @Dependency(AntigravityNativeReplyClient.self) var native
        guard let snapshot = try await native.read(conversationID, nativeTurnID, transcriptPath), snapshot.idle else { return nil }
        if snapshot.isLatestTurn, await isTerminalInterrupted(conversationID: conversationID) {
            return .interrupted("The native Antigravity turn was interrupted.")
        }
        if let answer = snapshot.answer, !answer.isEmpty {
            return .succeeded(answer)
        }
        if !snapshot.isLatestTurn {
            return .interrupted("This Antigravity turn was continued by a later input before its final answer could be verified. Its message was not sent again.")
        }
        if snapshot.endedWithError {
            return .interrupted("The native Antigravity turn ended with an error before completing. Its message was not sent again.")
        }
        return nil
    }

    public func latestCompletedReply(conversationID: String, afterNativeTurnID: String, transcriptPath: String) async throws -> AgentNativeLatestReply? {
        @Dependency(AntigravityNativeReplyClient.self) var native
        guard let snapshot = try await native.read(conversationID, afterNativeTurnID, transcriptPath), snapshot.idle else {
            return nil
        }
        if await isTerminalInterrupted(conversationID: conversationID) {
            return nil
        }
        if let latest = snapshot.latestReply {
            return latest
        }
        if snapshot.isLatestTurn, let answer = snapshot.answer, !answer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return .init(turnID: afterNativeTurnID, text: answer, isFollowUpTurn: false)
        }
        return nil
    }

    public func backgroundReplyStatus(
        conversationID: String,
        nativeTurnID: String,
        transcriptPath: String,
        savedReplyText: String
    ) async throws -> AgentNativeBackgroundReplyStatus {
        @Dependency(AntigravityNativeReplyClient.self) var native
        guard let snapshot = try await native.read(conversationID, nativeTurnID, transcriptPath), snapshot.idle else {
            return .unknown
        }
        if snapshot.isLatestTurn, await isTerminalInterrupted(conversationID: conversationID) {
            return .superseded(interruptedReason: "The native Antigravity turn was interrupted.")
        }
        let saved = savedReplyText.trimmingCharacters(in: .whitespacesAndNewlines)
        if let answer = snapshot.answer?.trimmingCharacters(in: .whitespacesAndNewlines), !answer.isEmpty {
            return answer == saved ? .intact : .superseded(interruptedReason: nil)
        }
        if !snapshot.isLatestTurn {
            return .superseded(interruptedReason: "This Antigravity turn was continued by a later input before its final answer could be verified. Its message was not sent again.")
        }
        if snapshot.endedWithError {
            return .superseded(interruptedReason: "The native Antigravity turn ended with an error before completing. Its message was not sent again.")
        }
        if !saved.isEmpty, snapshot.supersededAnswers.contains(saved) {
            return .superseded(interruptedReason: nil)
        }
        return .unknown
    }

    private func isTerminalInterrupted(conversationID: String) async -> Bool {
        let panes = await host?.agentPanesIfAvailable() ?? []
        for pane in panes {
            guard
                let host, let origin = await host.eventOrigin(paneID: pane), origin.conversationID == conversationID,
                let lines = await host.terminalSnapshot(paneID: pane), Self.isInterrupted(lines) else { continue }
            return true
        }
        return false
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
    static let knownNonInputRecordTypes: Set = [
        "PLANNER_RESPONSE",
        "GENERIC",
        "TOOL_RESPONSE",
        "COMMAND_OUTPUT",
        "ERROR_MESSAGE",
        "ERROR",
        "SYSTEM_MESSAGE",
        "CHECKPOINT",
    ]

    static func nativeStepsDatabaseURL(forTranscriptPath path: String) -> URL? {
        let file = URL(fileURLWithPath: path).resolvingSymlinksInPath()
        let logs = file.deletingLastPathComponent()
        let system = logs.deletingLastPathComponent()
        let artifact = system.deletingLastPathComponent()
        let id = artifact.lastPathComponent
        guard
            UUID(uuidString: id) != nil,
            ["transcript.jsonl", "transcript_full.jsonl"].contains(file.lastPathComponent),
            logs.lastPathComponent == "logs",
            system.lastPathComponent == ".system_generated",
            artifact.deletingLastPathComponent().lastPathComponent == "brain" else {
            return nil
        }
        return artifact.deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("conversations")
            .appendingPathComponent("\(id).db")
    }

    enum OmittedNativeErrorVerification: Equatable, Sendable {
        case verified
        case invalid
        case transientFailure
    }

    private static func isTransientSQLiteCode(_ code: Int32) -> Bool {
        let base = code & 0xFF
        return base == SQLITE_BUSY || base == SQLITE_LOCKED
    }

    static func verifyOmittedNativeErrorSteps(transcriptPath: String, from low: Int, through high: Int) -> OmittedNativeErrorVerification {
        guard let databaseURL = nativeStepsDatabaseURL(forTranscriptPath: transcriptPath) else { return .invalid }
        return verifyOmittedNativeErrorSteps(databaseURL: databaseURL, from: low, through: high)
    }

    static func verifyOmittedNativeErrorSteps(databaseURL: URL, from low: Int, through high: Int) -> OmittedNativeErrorVerification {
        var connection: OpaquePointer?
        defer {
            if let connection {
                sqlite3_close(connection)
            }
        }
        var identity: (dev_t, ino_t)?
        return verifyOmittedNativeErrorSteps(
            databaseURL: databaseURL,
            from: low,
            through: high,
            connection: &connection,
            identity: &identity
        )
    }

    private static func verifyOmittedNativeErrorSteps(
        databaseURL: URL,
        from low: Int,
        through high: Int,
        connection: inout OpaquePointer?,
        identity: inout (dev_t, ino_t)?
    ) -> OmittedNativeErrorVerification {
        guard low >= 0, high >= low else { return .invalid }
        if connection == nil {
            var info = stat()
            guard
                lstat(databaseURL.path, &info) == 0,
                info.st_mode & S_IFMT == S_IFREG,
                info.st_uid == getuid() else {
                return .invalid
            }
            var db: OpaquePointer?
            var opened = sqlite3_open_v2(databaseURL.path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_NOMUTEX, nil)
            if opened != SQLITE_OK {
                if let failed = db {
                    sqlite3_close(failed)
                    db = nil
                }
                if isTransientSQLiteCode(opened) {
                    return .transientFailure
                }
                opened = sqlite3_open_v2(databaseURL.path, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX, nil)
            }
            guard opened == SQLITE_OK, let db else {
                if let db {
                    sqlite3_close(db)
                }
                return isTransientSQLiteCode(opened) ? .transientFailure : .invalid
            }
            sqlite3_busy_timeout(db, 50)
            let pragmaRC = sqlite3_exec(db, "PRAGMA query_only=ON", nil, nil, nil)
            guard pragmaRC == SQLITE_OK else {
                sqlite3_close(db)
                return isTransientSQLiteCode(pragmaRC) ? .transientFailure : .invalid
            }
            connection = db
            identity = (info.st_dev, info.st_ino)
        }
        guard let db = connection else { return .invalid }
        var statement: OpaquePointer?
        let prepareRC = sqlite3_prepare_v2(db, "SELECT idx, step_type, status FROM steps WHERE idx >= ?1 AND idx <= ?2", -1, &statement, nil)
        guard prepareRC == SQLITE_OK, let statement else {
            return isTransientSQLiteCode(prepareRC) ? .transientFailure : .invalid
        }
        defer { sqlite3_finalize(statement) }
        guard
            sqlite3_bind_int64(statement, 1, Int64(low)) == SQLITE_OK,
            sqlite3_bind_int64(statement, 2, Int64(high)) == SQLITE_OK else {
            return .invalid
        }
        var seen: Set<Int> = []
        while true {
            let rc = sqlite3_step(statement)
            if rc == SQLITE_ROW {
                let idx = Int(sqlite3_column_int64(statement, 0))
                let stepType = sqlite3_column_int(statement, 1)
                let status = sqlite3_column_int(statement, 2)
                // Antigravity omits terminal ERROR records (step_type=17, status DONE=3 or CANCELED=5)
                // from transcript JSONL while committing them in conversations/<id>.db.
                guard idx >= low, idx <= high, stepType == 17, status == 3 || status == 5 else {
                    return .invalid
                }
                seen.insert(idx)
            } else if rc == SQLITE_DONE {
                return seen.count == (high - low + 1) ? .verified : .invalid
            } else {
                return isTransientSQLiteCode(rc) ? .transientFailure : .invalid
            }
        }
    }

    static func read(id: String, turn: String, path: String) throws -> AntigravityNativeReplySnapshot? {
        guard UUID(uuidString: id) != nil else { return nil }
        let file = URL(fileURLWithPath: path).resolvingSymlinksInPath()
        let logs = file.deletingLastPathComponent(), system = logs.deletingLastPathComponent(), artifact = system.deletingLastPathComponent()
        guard
            ["transcript.jsonl", "transcript_full.jsonl"].contains(file.lastPathComponent), logs.lastPathComponent == "logs", system.lastPathComponent == ".system_generated", artifact.lastPathComponent == id,
            artifact.deletingLastPathComponent().lastPathComponent == "brain" else { return nil }
        let root = artifact.deletingLastPathComponent().deletingLastPathComponent()
        let database = root.appendingPathComponent("conversation_summaries.db")
        let nativeStepsDatabaseURL = root.appendingPathComponent("conversations").appendingPathComponent("\(id).db")
        var connection: OpaquePointer?
        guard sqlite3_open_v2(database.path, &connection, SQLITE_OPEN_READWRITE | SQLITE_OPEN_NOMUTEX, nil) == SQLITE_OK, let connection else {
            if let connection {
                sqlite3_close(connection)
            }
            return nil
        }
        defer { sqlite3_close(connection) }
        guard sqlite3_exec(connection, "PRAGMA query_only=ON", nil, nil, nil) == SQLITE_OK else { return nil }
        var nativeStepsDB: OpaquePointer?
        var nativeStepsIdentity: (dev_t, ino_t)?
        defer {
            if let nativeStepsDB {
                sqlite3_close(nativeStepsDB)
            }
        }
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
        var expectedStep: Int?
        var atTurnEnd = true, isLatestTurn = true, currentTurnEndedWithError = false
        var latestReply: AgentNativeLatestReply?
        var supersededInTurn: Set<String> = []
        for line in lines.reversed() {
            guard
                let row = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any],
                let step = row["step_index"] as? Int,
                step >= 0,
                let type = row["type"] as? String else { return nil }
            let rowSource: String?
            if let rawSource = row["source"], !(rawSource is NSNull) {
                guard let parsed = rawSource as? String, !parsed.isEmpty else { return nil }
                rowSource = parsed
            } else {
                rowSource = nil
            }
            if tail == -1 {
                if step + 1 == count {
                    tail = step
                } else if
                    step + 1 < count,
                    verifyOmittedNativeErrorSteps(
                        databaseURL: nativeStepsDatabaseURL,
                        from: step + 1,
                        through: count - 1,
                        connection: &nativeStepsDB,
                        identity: &nativeStepsIdentity
                    ) == .verified {
                    tail = count - 1
                    atTurnEnd = false
                    currentTurnEndedWithError = true
                } else {
                    return nil
                }
            } else if step != expectedStep {
                guard
                    let expectedStep, step < expectedStep,
                    verifyOmittedNativeErrorSteps(
                        databaseURL: nativeStepsDatabaseURL,
                        from: step + 1,
                        through: expectedStep,
                        connection: &nativeStepsDB,
                        identity: &nativeStepsIdentity
                    ) == .verified else { return nil }
                if atTurnEnd {
                    currentTurnEndedWithError = true
                }
                atTurnEnd = false
            }
            expectedStep = step - 1
            if type == "USER_INPUT" {
                if rowSource == "SYSTEM_SDK" {
                    atTurnEnd = false
                    continue
                }
                guard rowSource == "USER_EXPLICIT" else { return nil }
                let currentTurnID = "step-\(step)"
                if isLatestTurn {
                    if
                        let content = answer,
                        !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        latestReply = .init(turnID: currentTurnID, text: content, isFollowUpTurn: currentTurnID != turn)
                    }
                }
                if turn == currentTurnID {
                    found = true
                    break
                }
                answer = nil
                supersededInTurn.removeAll()
                atTurnEnd = true
                currentTurnEndedWithError = false
                isLatestTurn = false
            } else {
                guard Self.knownNonInputRecordTypes.contains(type) else { return nil }
                if let rowSource {
                    // Fail closed if a user-attributed record is not typed as USER_INPUT.
                    guard !rowSource.hasPrefix("USER_") else { return nil }
                }
                let isCompletePlannerReply: Bool
                if type == "PLANNER_RESPONSE" {
                    let toolCalls: [Any]
                    if let rawTools = row["tool_calls"], !(rawTools is NSNull) {
                        guard let parsedTools = rawTools as? [Any] else { return nil }
                        toolCalls = parsedTools
                    } else {
                        toolCalls = []
                    }
                    let truncated = row["truncated_fields"] as? [String] ?? []
                    isCompletePlannerReply = row["status"] as? String == "DONE"
                        && toolCalls.isEmpty
                        && !truncated.contains("content")
                        && !truncated.contains("tool_calls")
                } else {
                    isCompletePlannerReply = false
                }
                if atTurnEnd {
                    atTurnEnd = false
                    if isCompletePlannerReply {
                        answer = row["content"] as? String
                    }
                } else if
                    isCompletePlannerReply,
                    let content = (row["content"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                    !content.isEmpty {
                    supersededInTurn.insert(content)
                }
            }
        }
        if let expectedIdentity = nativeStepsIdentity {
            var afterInfo = stat()
            guard
                lstat(nativeStepsDatabaseURL.path, &afterInfo) == 0,
                afterInfo.st_dev == expectedIdentity.0,
                afterInfo.st_ino == expectedIdentity.1 else {
                return nil
            }
        }
        guard
            found, tail + 1 == count, before == summary(),
            try (FileManager.default.attributesOfItem(atPath: file.path) as NSDictionary).isEqual(to: attributes) else { return nil }
        return .init(
            answer: answer,
            idle: true,
            isLatestTurn: isLatestTurn,
            latestReply: latestReply,
            supersededAnswers: supersededInTurn,
            endedWithError: answer == nil && currentTurnEndedWithError
        )
    }
}
