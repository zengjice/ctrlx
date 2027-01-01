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
    var readAllowingActive: (@Sendable (_ conversationID: String, _ nativeTurnID: String, _ path: String) async throws -> AntigravityNativeReplySnapshot?)?
}

struct AntigravityNativeReplySnapshot: Sendable {
    let answer: String?
    let idle: Bool
    let isLatestTurn: Bool
    let latestReply: AgentNativeLatestReply?
    let supersededAnswers: Set<String>
    let endedWithError: Bool
    let isRunning: Bool

    init(
        answer: String?,
        idle: Bool,
        isLatestTurn: Bool,
        latestReply: AgentNativeLatestReply? = nil,
        supersededAnswers: Set<String> = [],
        endedWithError: Bool = false,
        isRunning: Bool = false
    ) {
        self.answer = answer
        self.idle = idle
        self.isLatestTurn = isLatestTurn
        self.latestReply = latestReply
        self.supersededAnswers = supersededAnswers
        self.endedWithError = endedWithError
        self.isRunning = isRunning
    }
}

extension AntigravityNativeReplyClient: DependencyKey {
    static let liveValue = Self(
        read: { id, turn, path in try AntigravityNativeReplyReader.read(id: id, turn: turn, path: path) },
        readAllowingActive: { id, turn, path in try AntigravityNativeReplyReader.read(id: id, turn: turn, path: path, allowActive: true) }
    )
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
        let snapshot: AntigravityNativeReplySnapshot? = if let readAllowingActive = native.readAllowingActive {
            try await readAllowingActive(conversationID, nativeTurnID, transcriptPath)
        } else {
            try await native.read(conversationID, nativeTurnID, transcriptPath)
        }
        guard let snapshot else {
            return .unknown
        }
        if !snapshot.idle {
            guard
                Self.matchesActiveBackgroundReply(snapshot, savedReplyText: savedReplyText),
                !(await isTerminalInterrupted(conversationID: conversationID)) else {
                return .unknown
            }
            return .active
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

    public nonisolated func isActiveBackgroundTurnUnchangedSync(
        conversationID: String,
        nativeTurnID: String,
        transcriptPath: String,
        savedReplyText: String
    ) -> Bool {
        guard
            let snapshot = try? AntigravityNativeReplyReader.read(
                id: conversationID,
                turn: nativeTurnID,
                path: transcriptPath,
                allowActive: true
            ) else {
            return false
        }
        return Self.matchesActiveBackgroundReply(snapshot, savedReplyText: savedReplyText)
    }

    public func verifyLiveTurnIntact(
        conversationID: String,
        nativeTurnID: String,
        transcriptPath: String,
        allowIdle: Bool
    ) async throws -> Bool? {
        guard AntigravityNativeReplyReader.nativeStepsDatabaseURL(forTranscriptPath: transcriptPath) != nil else {
            return nil
        }
        @Dependency(AntigravityNativeReplyClient.self) var native
        let snapshot: AntigravityNativeReplySnapshot? = if let readAllowingActive = native.readAllowingActive {
            try await readAllowingActive(conversationID, nativeTurnID, transcriptPath)
        } else {
            try await native.read(conversationID, nativeTurnID, transcriptPath)
        }
        guard let snapshot else { return false }
        if snapshot.endedWithError {
            return false
        }
        if snapshot.isLatestTurn, await isTerminalInterrupted(conversationID: conversationID) {
            return false
        }
        return Self.matchesIntactLiveTurn(snapshot, allowIdle: allowIdle)
    }

    public nonisolated func isLiveTurnIntactSync(
        conversationID: String,
        nativeTurnID: String,
        transcriptPath: String,
        allowIdle: Bool
    ) -> Bool {
        guard AntigravityNativeReplyReader.nativeStepsDatabaseURL(forTranscriptPath: transcriptPath) != nil else {
            return true
        }
        guard
            let snapshot = try? AntigravityNativeReplyReader.read(
                id: conversationID,
                turn: nativeTurnID,
                path: transcriptPath,
                allowActive: true
            ) else {
            return false
        }
        return Self.matchesIntactLiveTurn(snapshot, allowIdle: allowIdle)
    }

    private static func matchesIntactLiveTurn(_ snapshot: AntigravityNativeReplySnapshot, allowIdle: Bool) -> Bool {
        guard !snapshot.endedWithError else { return false }
        if !snapshot.idle {
            return snapshot.isRunning && snapshot.isLatestTurn
        }
        return allowIdle
    }

    private static func matchesActiveBackgroundReply(_ snapshot: AntigravityNativeReplySnapshot, savedReplyText: String) -> Bool {
        guard !snapshot.idle, snapshot.isLatestTurn, !snapshot.endedWithError else {
            return false
        }
        if !snapshot.isRunning {
            let saved = savedReplyText.trimmingCharacters(in: .whitespacesAndNewlines)
            if !saved.isEmpty {
                let trimmedAnswer = snapshot.answer?.trimmingCharacters(in: .whitespacesAndNewlines)
                return trimmedAnswer == saved || snapshot.supersededAnswers.contains(saved)
            }
        }
        return true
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
        case verified(hasTerminalError: Bool)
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

    private static func openNativeStepsDB(
        databaseURL: URL,
        connection: inout OpaquePointer?,
        identity: inout (dev_t, ino_t)?
    ) -> Int32 {
        if connection != nil {
            return SQLITE_OK
        }
        var info = stat()
        guard
            lstat(databaseURL.path, &info) == 0,
            info.st_mode & S_IFMT == S_IFREG,
            info.st_uid == getuid() else {
            return SQLITE_CANTOPEN
        }
        var db: OpaquePointer?
        var opened = sqlite3_open_v2(databaseURL.path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_NOMUTEX, nil)
        if opened != SQLITE_OK {
            if let failed = db {
                sqlite3_close(failed)
                db = nil
            }
            if isTransientSQLiteCode(opened) {
                return opened
            }
            opened = sqlite3_open_v2(databaseURL.path, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX, nil)
        }
        guard opened == SQLITE_OK, let db else {
            if let db {
                sqlite3_close(db)
            }
            return opened
        }
        sqlite3_busy_timeout(db, 50)
        let pragmaRC = sqlite3_exec(db, "PRAGMA query_only=ON", nil, nil, nil)
        guard pragmaRC == SQLITE_OK else {
            sqlite3_close(db)
            return pragmaRC
        }
        connection = db
        identity = (info.st_dev, info.st_ino)
        return SQLITE_OK
    }

    private static func isTerminalNativeErrorStep(stepType: Int32, status: Int32) -> Bool {
        // Native ERROR steps use DONE=3 on current Antigravity builds and DONE=5 on legacy builds.
        stepType == 17 && (status == 3 || status == 5)
    }

    private static func isOmittedNativeNonReplyStep(stepType: Int32, status: Int32) -> Bool {
        // Antigravity omits committed terminal ERROR records (step_type=17, status DONE=3 or legacy DONE=5)
        // and canceled tool steps (step_type=132, status CORTEX_STEP_STATUS_CANCELED=6) from transcript JSONL
        // while keeping them in conversations/<id>.db. Never skip USER_INPUT (14), PLANNER_RESPONSE (15),
        // or non-canceled tool steps (132 with status 1/2/3/5/9).
        isTerminalNativeErrorStep(stepType: stepType, status: status)
            || (stepType == 132 && status == 6)
    }

    private static func verifyOmittedNativeErrorSteps(
        databaseURL: URL,
        from low: Int,
        through high: Int,
        connection: inout OpaquePointer?,
        identity: inout (dev_t, ino_t)?
    ) -> OmittedNativeErrorVerification {
        guard low >= 0, high >= low else { return .invalid }
        let openRC = openNativeStepsDB(databaseURL: databaseURL, connection: &connection, identity: &identity)
        guard openRC == SQLITE_OK, let db = connection else {
            return isTransientSQLiteCode(openRC) ? .transientFailure : .invalid
        }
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
        var hasTerminalError = false
        while true {
            let rc = sqlite3_step(statement)
            if rc == SQLITE_ROW {
                let idx = Int(sqlite3_column_int64(statement, 0))
                let stepType = sqlite3_column_int(statement, 1)
                let status = sqlite3_column_int(statement, 2)
                guard idx >= low, idx <= high, isOmittedNativeNonReplyStep(stepType: stepType, status: status) else {
                    return .invalid
                }
                if isTerminalNativeErrorStep(stepType: stepType, status: status) {
                    hasTerminalError = true
                }
                seen.insert(idx)
            } else if rc == SQLITE_DONE {
                return seen.count == (high - low + 1) ? .verified(hasTerminalError: hasTerminalError) : .invalid
            } else {
                return isTransientSQLiteCode(rc) ? .transientFailure : .invalid
            }
        }
    }

    /// Confirms that unflushed tail steps in `conversations/<id>.db` during
    /// `CASCADE_RUN_STATUS_RUNNING` belong to the current turn (no new `USER_INPUT`
    /// step_type=14, no committed terminal error) and include an in-flight step.
    private static func verifyInFlightRunningTailSteps(
        databaseURL: URL,
        from low: Int,
        through high: Int,
        connection: inout OpaquePointer?,
        identity: inout (dev_t, ino_t)?
    ) -> Bool {
        guard low >= 0, high >= low else { return false }
        guard
            openNativeStepsDB(databaseURL: databaseURL, connection: &connection, identity: &identity) == SQLITE_OK,
            let db = connection else {
            return false
        }
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT idx, step_type, status FROM steps WHERE idx >= ?1 AND idx <= ?2", -1, &statement, nil) == SQLITE_OK, let statement else {
            return false
        }
        defer { sqlite3_finalize(statement) }
        guard
            sqlite3_bind_int64(statement, 1, Int64(low)) == SQLITE_OK,
            sqlite3_bind_int64(statement, 2, Int64(high)) == SQLITE_OK else {
            return false
        }
        var seen: Set<Int> = []
        var sawInFlight = false
        while true {
            let rc = sqlite3_step(statement)
            if rc == SQLITE_ROW {
                let idx = Int(sqlite3_column_int64(statement, 0))
                let stepType = sqlite3_column_int(statement, 1)
                let status = sqlite3_column_int(statement, 2)
                guard idx >= low, idx <= high, stepType != 14 else { return false }
                if isTerminalNativeErrorStep(stepType: stepType, status: status) {
                    return false
                }
                if status == 1 || status == 2 {
                    sawInFlight = true
                }
                seen.insert(idx)
            } else if rc == SQLITE_DONE {
                return seen.count == (high - low + 1) && sawInFlight
            } else {
                return false
            }
        }
    }

    private static func isConversationKilled(
        summaryConnection: OpaquePointer,
        conversationID id: String
    ) -> Bool {
        var hasKilledColumn = false
        var pragmaStmt: OpaquePointer?
        if sqlite3_prepare_v2(summaryConnection, "PRAGMA table_info(conversation_summaries)", -1, &pragmaStmt, nil) == SQLITE_OK, let pragmaStmt {
            defer { sqlite3_finalize(pragmaStmt) }
            while sqlite3_step(pragmaStmt) == SQLITE_ROW {
                if let namePtr = sqlite3_column_text(pragmaStmt, 1), String(cString: namePtr) == "killed" {
                    hasKilledColumn = true
                    break
                }
            }
        }
        guard hasKilledColumn else { return false }
        var killedStmt: OpaquePointer?
        guard sqlite3_prepare_v2(summaryConnection, "SELECT killed FROM conversation_summaries WHERE conversation_id=?", -1, &killedStmt, nil) == SQLITE_OK, let killedStmt else {
            return false
        }
        defer { sqlite3_finalize(killedStmt) }
        return id.withCString { pointer in
            guard sqlite3_bind_text(killedStmt, 1, pointer, -1, nil) == SQLITE_OK, sqlite3_step(killedStmt) == SQLITE_ROW else {
                return false
            }
            return sqlite3_column_int64(killedStmt, 0) != 0
        }
    }

    private static func isWaitingFlagTruthy(statement: OpaquePointer, columnIndex: Int32) -> Bool {
        let colType = sqlite3_column_type(statement, columnIndex)
        if colType == SQLITE_INTEGER {
            return sqlite3_column_int64(statement, columnIndex) != 0
        }
        if colType == SQLITE_TEXT, let text = sqlite3_column_text(statement, columnIndex) {
            let normalized = String(cString: text).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return !normalized.isEmpty && !["0", "false", "no"].contains(normalized)
        }
        return false
    }

    private static func hasActiveSteps(in databaseURL: URL) -> Bool {
        var db: OpaquePointer?
        var identity: (dev_t, ino_t)?
        defer {
            if let db {
                sqlite3_close(db)
            }
        }
        guard
            openNativeStepsDB(databaseURL: databaseURL, connection: &db, identity: &identity) == SQLITE_OK,
            let db else {
            return false
        }
        var activeStmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT 1 FROM steps WHERE status IN (1, 2) LIMIT 1", -1, &activeStmt, nil) == SQLITE_OK, let activeStmt else {
            return false
        }
        defer { sqlite3_finalize(activeStmt) }
        return sqlite3_step(activeStmt) == SQLITE_ROW
    }

    /// Fail-closed check matching sidecar active-work rules: when Antigravity reports
    /// `CASCADE_RUN_STATUS_IDLE` with `not_fully_idle != 0`, require positive proof of
    /// a pending/running native step, waiting step, or live active child sub-conversation
    /// (rejecting stale/fake-busy `not_fully_idle = 1` flags and killed sub-conversations).
    private static func hasConfirmedActiveWork(
        summaryConnection: OpaquePointer,
        conversationID id: String,
        nativeStepsDatabaseURL: URL,
        nativeStepsDB: inout OpaquePointer?,
        nativeStepsIdentity: inout (dev_t, ino_t)?
    ) -> Bool {
        var columns: Set<String> = []
        var pragmaStmt: OpaquePointer?
        if sqlite3_prepare_v2(summaryConnection, "PRAGMA table_info(conversation_summaries)", -1, &pragmaStmt, nil) == SQLITE_OK, let pragmaStmt {
            defer { sqlite3_finalize(pragmaStmt) }
            while sqlite3_step(pragmaStmt) == SQLITE_ROW {
                if let namePtr = sqlite3_column_text(pragmaStmt, 1) {
                    columns.insert(String(cString: namePtr))
                }
            }
        }
        if columns.contains("has_waiting_steps") {
            var waitingStmt: OpaquePointer?
            if sqlite3_prepare_v2(summaryConnection, "SELECT has_waiting_steps FROM conversation_summaries WHERE conversation_id=?", -1, &waitingStmt, nil) == SQLITE_OK, let waitingStmt {
                defer { sqlite3_finalize(waitingStmt) }
                let hasWaiting = id.withCString { pointer -> Bool in
                    guard sqlite3_bind_text(waitingStmt, 1, pointer, -1, nil) == SQLITE_OK, sqlite3_step(waitingStmt) == SQLITE_ROW else {
                        return false
                    }
                    return isWaitingFlagTruthy(statement: waitingStmt, columnIndex: 0)
                }
                if hasWaiting {
                    return true
                }
            }
        }
        let childColumns = ["parent_conversation_id", "spawner_conversation_id"].filter { columns.contains($0) }
        if !childColumns.isEmpty {
            let whereChild = childColumns.map { "LOWER(\($0))=LOWER(?)" }.joined(separator: " OR ")
            let killedFilter = columns.contains("killed") ? " AND (killed IS NULL OR killed = 0)" : ""
            let hasWaitingCol = columns.contains("has_waiting_steps")
            let waitingSelect = hasWaitingCol ? ", has_waiting_steps" : ""
            let sql = """
            SELECT conversation_id, status, not_fully_idle\(waitingSelect)
            FROM conversation_summaries
            WHERE (\(whereChild))\(killedFilter)
              AND (status = 'CASCADE_RUN_STATUS_RUNNING' OR (status = 'CASCADE_RUN_STATUS_IDLE' AND not_fully_idle != 0))
            """
            var childStmt: OpaquePointer?
            if sqlite3_prepare_v2(summaryConnection, sql, -1, &childStmt, nil) == SQLITE_OK, let childStmt {
                defer { sqlite3_finalize(childStmt) }
                let conversationsDir = nativeStepsDatabaseURL.deletingLastPathComponent()
                let hasActiveChild = id.withCString { pointer -> Bool in
                    for index in 1...childColumns.count {
                        guard sqlite3_bind_text(childStmt, Int32(index), pointer, -1, nil) == SQLITE_OK else {
                            return false
                        }
                    }
                    while sqlite3_step(childStmt) == SQLITE_ROW {
                        guard
                            let childIDPtr = sqlite3_column_text(childStmt, 0),
                            let statusPtr = sqlite3_column_text(childStmt, 1) else {
                            continue
                        }
                        let childID = String(cString: childIDPtr)
                        let childStatus = String(cString: statusPtr)
                        if childStatus == "CASCADE_RUN_STATUS_RUNNING" {
                            return true
                        }
                        if childStatus == "CASCADE_RUN_STATUS_IDLE", sqlite3_column_int(childStmt, 2) != 0 {
                            if hasWaitingCol, isWaitingFlagTruthy(statement: childStmt, columnIndex: 3) {
                                return true
                            }
                            if UUID(uuidString: childID) != nil, childID.lowercased() != id.lowercased() {
                                let childDBURL = conversationsDir.appendingPathComponent("\(childID).db")
                                if hasActiveSteps(in: childDBURL) {
                                    return true
                                }
                            }
                        }
                    }
                    return false
                }
                if hasActiveChild {
                    return true
                }
            }
        }
        guard
            openNativeStepsDB(databaseURL: nativeStepsDatabaseURL, connection: &nativeStepsDB, identity: &nativeStepsIdentity) == SQLITE_OK,
            let db = nativeStepsDB else {
            return false
        }
        var activeStmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT 1 FROM steps WHERE status IN (1, 2) LIMIT 1", -1, &activeStmt, nil) == SQLITE_OK, let activeStmt else {
            return false
        }
        defer { sqlite3_finalize(activeStmt) }
        return sqlite3_step(activeStmt) == SQLITE_ROW
    }

    private struct SummarySnapshot: Equatable {
        let status: String
        let notFullyIdle: Int32
        let stepCount: Int
        let modified: String

        var isIdle: Bool {
            status == "CASCADE_RUN_STATUS_IDLE" && notFullyIdle == 0
        }

        var isRunning: Bool {
            status == "CASCADE_RUN_STATUS_RUNNING"
        }

        var isIdleWithPendingWork: Bool {
            status == "CASCADE_RUN_STATUS_IDLE" && notFullyIdle != 0
        }
    }

    static func read(id: String, turn: String, path: String, allowActive: Bool = false) throws -> AntigravityNativeReplySnapshot? {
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
        sqlite3_busy_timeout(connection, 50)
        guard sqlite3_exec(connection, "PRAGMA query_only=ON", nil, nil, nil) == SQLITE_OK else { return nil }
        var nativeStepsDB: OpaquePointer?
        var nativeStepsIdentity: (dev_t, ino_t)?
        defer {
            if let nativeStepsDB {
                sqlite3_close(nativeStepsDB)
            }
        }
        func summary() -> SummarySnapshot? {
            var statement: OpaquePointer?
            guard sqlite3_prepare_v2(connection, "SELECT status,not_fully_idle,step_count,last_modified_time FROM conversation_summaries WHERE conversation_id=?", -1, &statement, nil) == SQLITE_OK, let statement else { return nil }
            return id.withCString { pointer in
                defer { sqlite3_finalize(statement) }
                guard
                    sqlite3_bind_text(statement, 1, pointer, -1, nil) == SQLITE_OK, sqlite3_step(statement) == SQLITE_ROW,
                    let statusPtr = sqlite3_column_text(statement, 0),
                    let revisionPtr = sqlite3_column_text(statement, 3) else { return nil }
                let snap = SummarySnapshot(
                    status: String(cString: statusPtr),
                    notFullyIdle: sqlite3_column_int(statement, 1),
                    stepCount: Int(sqlite3_column_int64(statement, 2)),
                    modified: String(cString: revisionPtr)
                )
                guard snap.isIdle || (allowActive && (snap.isRunning || snap.isIdleWithPendingWork)) else { return nil }
                return snap
            }
        }
        guard let before = summary() else { return nil }
        let count = before.stepCount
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
                    !before.isRunning,
                    step + 1 < count,
                    case let .verified(hasTerminalError) = verifyOmittedNativeErrorSteps(
                        databaseURL: nativeStepsDatabaseURL,
                        from: step + 1,
                        through: count - 1,
                        connection: &nativeStepsDB,
                        identity: &nativeStepsIdentity
                    ) {
                    tail = count - 1
                    atTurnEnd = false
                    if hasTerminalError {
                        currentTurnEndedWithError = true
                    }
                } else if
                    before.isRunning,
                    step + 1 < count,
                    verifyInFlightRunningTailSteps(
                        databaseURL: nativeStepsDatabaseURL,
                        from: step + 1,
                        through: count - 1,
                        connection: &nativeStepsDB,
                        identity: &nativeStepsIdentity
                    ) {
                    tail = count - 1
                    atTurnEnd = false
                } else {
                    return nil
                }
            } else if step != expectedStep {
                guard
                    let expectedStep, step < expectedStep,
                    case let .verified(hasTerminalError) = verifyOmittedNativeErrorSteps(
                        databaseURL: nativeStepsDatabaseURL,
                        from: step + 1,
                        through: expectedStep,
                        connection: &nativeStepsDB,
                        identity: &nativeStepsIdentity
                    ) else { return nil }
                if atTurnEnd, hasTerminalError {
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
                    } else if type == "ERROR" || type == "ERROR_MESSAGE" {
                        currentTurnEndedWithError = true
                    }
                } else if
                    isCompletePlannerReply,
                    let content = (row["content"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                    !content.isEmpty {
                    supersededInTurn.insert(content)
                }
            }
        }
        if !before.isIdle, isConversationKilled(summaryConnection: connection, conversationID: id) {
            return nil
        }
        if before.isIdleWithPendingWork {
            guard
                hasConfirmedActiveWork(
                    summaryConnection: connection,
                    conversationID: id,
                    nativeStepsDatabaseURL: nativeStepsDatabaseURL,
                    nativeStepsDB: &nativeStepsDB,
                    nativeStepsIdentity: &nativeStepsIdentity
                ) else {
                return nil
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
            idle: before.isIdle,
            isLatestTurn: isLatestTurn,
            latestReply: latestReply,
            supersededAnswers: supersededInTurn,
            endedWithError: answer == nil && currentTurnEndedWithError,
            isRunning: before.isRunning
        )
    }
}
