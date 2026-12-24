import CSQLite
import CtrlxCommon
import CtrlxPluginProtocol
import Dependencies
import DependenciesMacros
import Foundation
#if canImport(Darwin)
    import Darwin
#elseif canImport(Glibc)
    import Glibc
#endif

/// Verified Antigravity native transcript location + pre-read idle summary stamp.
public struct AntigravityVerifiedTranscript: Equatable, Sendable {
    public let transcriptPath: String
    public let summaryDatabasePath: String
    public let stepCount: Int64?
    public let lastModifiedTime: String?
    public let baseRootPath: String?

    public init(
        transcriptPath: String,
        summaryDatabasePath: String,
        stepCount: Int64? = nil,
        lastModifiedTime: String? = nil,
        baseRootPath: String? = nil
    ) {
        self.transcriptPath = transcriptPath
        self.summaryDatabasePath = summaryDatabasePath
        self.stepCount = stepCount
        self.lastModifiedTime = lastModifiedTime
        self.baseRootPath = baseRootPath
    }
}

/// Locates and validates an Antigravity CLI (`agy`) native conversation
/// transcript and verifies idle status from `conversation_summaries.db`.
@DependencyClient
public struct AntigravityTranscriptClient: Sendable {
    public var locateLiveTranscript: @Sendable (_ geminiRoot: String, _ sessionID: String) async throws -> AntigravityVerifiedTranscript
    public var locateIdleTranscript: @Sendable (_ geminiRoot: String, _ sessionID: String) async throws -> AntigravityVerifiedTranscript
}

extension AntigravityTranscriptClient: DependencyKey {
    public static let liveValue = Self(locateLiveTranscript: { root, sessionID in
        try AntigravityContextExporter.locateTranscript(geminiRoot: root, sessionID: sessionID, requiresIdle: false)
    }, locateIdleTranscript: { root, sessionID in
        try AntigravityContextExporter.verifyIdleAndLocateTranscript(geminiRoot: root, sessionID: sessionID)
    })
}

/// Exports a verified Antigravity CLI (`agy 1.5.x`) native `transcript.jsonl`
/// into normalized `AgentHandoffItem` records.
///
/// Mirrors `AntigravityWorkflowTranscript` boundaries: keeps explicit user
/// requests (`USER_EXPLICIT`), skips `SYSTEM_SDK` hook injections and
/// `USER_IMPLICIT` subagent branches, and extracts final planner responses,
/// edited file paths, command calls, and errors.
public enum AntigravityContextExporter {
    private static let fileEditTools: Set = [
        "write_file",
        "edit_file",
        "replace_file_content",
        "multi_replace_file_content",
    ]

    public struct SummaryStamp: Equatable, Sendable {
        public let stepCount: Int64?
        public let lastModifiedTime: String?
    }

    private struct PendingCommand: Sendable {
        let id: String
        let sessionID: String
        let callID: String?
        let command: String
        let timestamp: Date?
        let turnID: String?
        let lineNumber: Int
    }

    private struct PendingFileEdit: Sendable {
        let id: String
        let sessionID: String
        let callID: String?
        let toolName: String
        let path: String
        let timestamp: Date?
        let turnID: String?
        let lineNumber: Int
    }

    private enum PendingBatchToolCall: Sendable {
        case command(String)
        case fileEdit(String)
        case other
    }

    private struct EmittedItem: Sendable {
        let lineNumber: Int
        let order: Int
        let item: AgentHandoffItem
    }

    public static func verifyIdleAndLocateTranscript(geminiRoot: String, sessionID: String) throws -> AntigravityVerifiedTranscript {
        try locateTranscript(geminiRoot: geminiRoot, sessionID: sessionID, requiresIdle: true)
    }

    static func locateTranscript(geminiRoot: String, sessionID: String, requiresIdle: Bool) throws -> AntigravityVerifiedTranscript {
        guard let uuid = UUID(uuidString: sessionID), geminiRoot.hasPrefix("/") else {
            throw AgentHandoffExportError("Invalid Antigravity conversation identity or Gemini configuration directory.")
        }
        let normalizedID = uuid.uuidString.lowercased()
        let rootResolved = URL(fileURLWithPath: geminiRoot).resolvingSymlinksInPath()
        let base = rootResolved.appendingPathComponent("antigravity-cli").resolvingSymlinksInPath()
        guard base.path == rootResolved.path + "/antigravity-cli" else {
            throw AgentHandoffExportError("Antigravity configuration directory escapes its Gemini root.")
        }
        let basePrefix = base.path + "/"

        let conversationsDir = base.appendingPathComponent("conversations").resolvingSymlinksInPath()
        guard conversationsDir.path.hasPrefix(basePrefix) else {
            throw AgentHandoffExportError("Antigravity conversations directory escapes its configuration directory.")
        }
        let dbFile = conversationsDir.appendingPathComponent(normalizedID + ".db").resolvingSymlinksInPath()
        guard dbFile.path.hasPrefix(basePrefix), dbFile.deletingLastPathComponent() == conversationsDir else {
            throw AgentHandoffExportError("Antigravity conversation database escapes its configuration directory.")
        }
        do {
            let handle = try FileHandle(forReadingFrom: dbFile)
            defer { try? handle.close() }
            guard try handle.read(upToCount: 16) == Data("SQLite format 3\0".utf8) else {
                throw AgentHandoffExportError("The native Antigravity conversation database is unavailable.")
            }
        } catch let error as AgentHandoffExportError {
            throw error
        } catch {
            throw AgentHandoffExportError("The native Antigravity conversation database could not be opened.")
        }

        let summariesDB = base.appendingPathComponent("conversation_summaries.db").resolvingSymlinksInPath()
        guard summariesDB.path.hasPrefix(basePrefix) else {
            throw AgentHandoffExportError("Antigravity summary database escapes its configuration directory.")
        }
        guard FileManager.default.fileExists(atPath: summariesDB.path) else {
            throw AgentHandoffExportError("The Antigravity conversation summary database is unavailable. Wait for the conversation to settle and try again.")
        }
        let summaryStamp = requiresIdle ? try verifySummaryIsIdle(databasePath: summariesDB.path, conversationID: normalizedID) : nil

        let brainRoot = base.appendingPathComponent("brain").resolvingSymlinksInPath()
        guard brainRoot.path.hasPrefix(basePrefix) else {
            throw AgentHandoffExportError("Antigravity brain directory escapes its configuration directory.")
        }
        let brainDir = brainRoot.appendingPathComponent(normalizedID).resolvingSymlinksInPath()
        guard brainDir.path.hasPrefix(brainRoot.path + "/") else {
            throw AgentHandoffExportError("Antigravity artifact directory escapes its configuration directory.")
        }
        let logsDir = brainDir.appendingPathComponent(".system_generated/logs")
        let transcript = logsDir.appendingPathComponent("transcript.jsonl").resolvingSymlinksInPath()
        guard transcript.path.hasPrefix(brainDir.path + "/"), transcript.path.hasPrefix(basePrefix) else {
            throw AgentHandoffExportError("Antigravity transcript path escapes its artifact directory.")
        }
        var transcriptStat = stat()
        if stat(transcript.path, &transcriptStat) != 0 {
            if errno == ENOENT {
                throw AgentHandoffExportError("The native Antigravity transcript file is unavailable for conversation \(sessionID).", reason: .historyMissing)
            }
            throw AgentHandoffExportError("Could not inspect the native Antigravity transcript file for conversation \(sessionID).")
        }
        guard (transcriptStat.st_mode & S_IFMT) == S_IFREG else {
            throw AgentHandoffExportError("Could not inspect the native Antigravity transcript file for conversation \(sessionID).")
        }
        return AntigravityVerifiedTranscript(
            transcriptPath: transcript.path,
            summaryDatabasePath: summariesDB.path,
            stepCount: summaryStamp?.stepCount,
            lastModifiedTime: summaryStamp?.lastModifiedTime,
            baseRootPath: base.path
        )
    }

    /// Reads `conversation_summaries.db` with `PRAGMA query_only=ON`. Matches
    /// `plugins/antigravity/bin/sidecar` WAL-safe opening semantics and fails
    /// closed when the database, row, or idle confirmation is missing.
    @discardableResult
    public static func verifySummaryIsIdle(databasePath: String, conversationID: String) throws -> SummaryStamp {
        guard let uuid = UUID(uuidString: conversationID) else {
            throw AgentHandoffExportError("Invalid Antigravity conversation ID.")
        }
        let normalizedID = uuid.uuidString.lowercased()

        var handle: OpaquePointer?
        var openStatus = sqlite3_open_v2(databasePath, &handle, SQLITE_OPEN_READWRITE, nil)
        if openStatus != SQLITE_OK {
            if let handle {
                sqlite3_close(handle)
            }
            handle = nil
            openStatus = sqlite3_open_v2(databasePath, &handle, SQLITE_OPEN_READONLY, nil)
        }
        guard openStatus == SQLITE_OK, let handle else {
            if let handle {
                sqlite3_close(handle)
            }
            throw AgentHandoffExportError("Could not inspect Antigravity conversation idle state.")
        }
        defer { sqlite3_close(handle) }
        sqlite3_busy_timeout(handle, 1_000)
        guard sqlite3_exec(handle, "PRAGMA query_only = ON;", nil, nil, nil) == SQLITE_OK else {
            throw AgentHandoffExportError("Could not enforce read-only mode on Antigravity summary database.")
        }

        let sql = "SELECT status, not_fully_idle, step_count, last_modified_time FROM conversation_summaries WHERE LOWER(conversation_id) = ?"
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
            throw AgentHandoffExportError("Could not query Antigravity conversation summary state.")
        }
        defer { sqlite3_finalize(statement) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        guard normalizedID.withCString({ sqlite3_bind_text(statement, 1, $0, -1, transient) }) == SQLITE_OK else {
            throw AgentHandoffExportError("Could not bind Antigravity conversation ID.")
        }

        let step = sqlite3_step(statement)
        guard step == SQLITE_ROW else {
            if step == SQLITE_DONE {
                throw AgentHandoffExportError("Antigravity conversation idle state is not recorded yet. Wait for the current turn to settle before handing off.")
            }
            throw AgentHandoffExportError("Failed while reading Antigravity conversation summary state.")
        }
        let status = sqlite3_column_text(statement, 0).map { String(cString: $0) } ?? ""
        let notFullyIdle = sqlite3_column_int64(statement, 1)
        guard status == "CASCADE_RUN_STATUS_IDLE", notFullyIdle == 0 else {
            throw AgentHandoffExportError("The Antigravity conversation is still running. Wait for it to become idle before handing off.")
        }
        let stepCount: Int64? = sqlite3_column_type(statement, 2) == SQLITE_NULL ? nil : sqlite3_column_int64(statement, 2)
        let lastModifiedTime: String? = sqlite3_column_text(statement, 3).map { String(cString: $0) }
        return SummaryStamp(stepCount: stepCount, lastModifiedTime: lastModifiedTime)
    }

    private struct TruncationRequest: Sendable {
        let stepIndex: Int?
        let type: String
        let fields: Set<String>
    }

    private struct TranscriptPassResult: Sendable {
        let readResult: AgentHandoffJSONLReader.Result
        let prefixes: [AgentHandoffJSONLReader.Result]
        let items: [AgentHandoffItem]
        let malformedLines: Int
        let maxStepIndex: Int64
        let truncationRequests: [Int: TruncationRequest]
        let checkpoint: Parser
    }

    /// Owns display checkpoints separately from the plugin's hooks and forms.
    actor ChatHistory {
        private struct Entry {
            let pass: TranscriptPassResult
            let used: ContinuousClock.Instant
        }

        private var entries: [String: Entry] = [:]

        func export(sessionID: String, filePath: String) throws -> AgentHandoffExport {
            guard UUID(uuidString: sessionID) != nil else {
                throw AgentHandoffExportError("Invalid Antigravity conversation ID.")
            }
            let key = sessionID.lowercased() + ":" + filePath
            let previous = entries[key]?.pass
            let pass: TranscriptPassResult
            do {
                pass = try parseTranscript(sessionID: sessionID, filePath: filePath, minLine: 0, overrides: [:], unrecoveredLines: [], budget: .init(), resuming: previous)
            } catch is AgentHandoffJSONLReader.PrefixChanged {
                entries[key] = nil
                pass = try parseTranscript(sessionID: sessionID, filePath: filePath, minLine: 0, overrides: [:], unrecoveredLines: [], budget: .init())
            }
            let exported = try finishExport(pass, sessionID: sessionID, filePath: filePath, minLine: 0, verifiedSummary: nil, budget: .init())
            // Recovery depends on a second native file. Do not reuse partial or
            // recovered parser state as an append-only checkpoint.
            if pass.truncationRequests.isEmpty, pass.malformedLines == 0, pass.readResult.omittedOversizedLines == 0 {
                entries[key] = Entry(pass: pass, used: .now)
                while entries.count > 3, let oldest = entries.min(by: { $0.value.used < $1.value.used })?.key {
                    entries[oldest] = nil
                }
            } else {
                entries[key] = nil
            }
            return exported
        }

        func clear() {
            entries.removeAll()
        }
    }

    public static func export(
        sessionID: String,
        filePath: String,
        afterCursor: String? = nil,
        verifiedSummary: AntigravityVerifiedTranscript? = nil,
        budget: AgentHandoffExportBudget = .init()
    ) throws -> AgentHandoffExport {
        guard UUID(uuidString: sessionID) != nil else {
            throw AgentHandoffExportError("Invalid Antigravity conversation ID.")
        }
        let minLine = try parseLineCursor(afterCursor)
        var chain: [AntigravityForkHistory.Segment] = []
        if let verifiedSummary {
            guard verifiedSummary.transcriptPath == filePath else { throw AntigravityForkHistory.invalid }
            chain = try AntigravityForkHistory.resolve(sessionID: sessionID, verified: verifiedSummary)
        }
        let firstPass = try parseTranscript(
            sessionID: sessionID,
            filePath: filePath,
            minLine: minLine,
            overrides: [:],
            unrecoveredLines: [],
            budget: budget, chain: chain
        )

        return try finishExport(firstPass, sessionID: sessionID, filePath: filePath, minLine: minLine, verifiedSummary: verifiedSummary, budget: budget, chain: chain)
    }

    private static func finishExport(_ firstPass: TranscriptPassResult, sessionID: String, filePath: String, minLine: Int, verifiedSummary: AntigravityVerifiedTranscript?, budget: AgentHandoffExportBudget, chain: [AntigravityForkHistory.Segment] = []) throws -> AgentHandoffExport {
        let finalPass: TranscriptPassResult
        let unrecoveredCount: Int
        if firstPass.truncationRequests.isEmpty {
            finalPass = firstPass
            unrecoveredCount = 0
        } else {
            let recovery = try loadFullTranscriptOverrides(
                reads: firstPass.prefixes + [firstPass.readResult],
                requests: firstPass.truncationRequests,
                verifiedSummary: verifiedSummary,
                budget: budget
            )
            let secondPass = try parseTranscript(
                sessionID: sessionID,
                filePath: filePath,
                minLine: minLine,
                overrides: recovery.overrides,
                unrecoveredLines: recovery.unrecovered,
                budget: budget, chain: chain
            )
            guard secondPass.readResult.evidence == firstPass.readResult.evidence, secondPass.prefixes == firstPass.prefixes else {
                throw AgentHandoffExportError("The Antigravity transcript changed while recovering truncated records. Try again once idle.")
            }
            finalPass = secondPass
            unrecoveredCount = recovery.unrecovered.count
        }

        for part in chain {
            try part.database.checkUnchanged()
            if part.id != sessionID {
                let after = try verifySummaryIsIdle(databasePath: part.transcript.summaryDatabasePath, conversationID: part.id)
                guard after.stepCount == part.transcript.stepCount, after.lastModifiedTime == part.transcript.lastModifiedTime else { throw AntigravityForkHistory.invalid }
            }
        }
        // Corroborate transcript steps against summary DB and confirm summary did not change while reading.
        if let verifiedSummary {
            if let stepCount = verifiedSummary.stepCount, finalPass.maxStepIndex >= 0, finalPass.maxStepIndex >= stepCount {
                throw AgentHandoffExportError("The Antigravity transcript has newer steps than its idle summary. Wait for the Agent to finish and try again.")
            }
            let after = try verifySummaryIsIdle(databasePath: verifiedSummary.summaryDatabasePath, conversationID: sessionID)
            guard after.stepCount == verifiedSummary.stepCount, after.lastModifiedTime == verifiedSummary.lastModifiedTime else {
                throw AgentHandoffExportError("The Antigravity conversation changed while exporting context. Try again once idle.")
            }
        }

        return AgentHandoffExport(
            pluginID: AntigravityPluginCore.pluginID,
            conversationID: sessionID,
            items: finalPass.items,
            evidence: finalPass.readResult.evidence,
            omittedAtSource: finalPass.readResult.omittedOversizedLines + finalPass.malformedLines + unrecoveredCount,
            inheritedConversationIDs: Set(chain.dropLast().map(\.id))
        )
    }

    private static func parseTranscript(
        sessionID: String,
        filePath: String,
        minLine: Int,
        overrides: [Int: [String: Any]],
        unrecoveredLines: Set<Int>,
        budget: AgentHandoffExportBudget,
        resuming: TranscriptPassResult? = nil,
        chain: [AntigravityForkHistory.Segment] = []
    ) throws -> TranscriptPassResult {
        var parser = resuming?.checkpoint ?? Parser(sessionID: sessionID, minLine: minLine, unrecoveredLines: unrecoveredLines, budget: budget, collectTruncations: overrides.isEmpty && unrecoveredLines.isEmpty)
        // One parser keeps the turn, pending tools and decoded-state budget
        // across native cuts. Line cursors remain local to the active file.
        var prefixes: [AgentHandoffJSONLReader.Result] = []
        var offset = 0
        func read(_ part: AntigravityForkHistory.Segment?) throws -> AgentHandoffJSONLReader.Result {
            let cursor: AntigravityForkHistory.Cursor?
            if let part, let source = chain.last {
                cursor = try AntigravityForkHistory.Cursor(segment: part, source: source.database)
                parser.sessionID = part.id
                if minLine > 0 {
                    guard minLine <= Int.max - offset else { throw AntigravityForkHistory.invalid }
                    parser.minLine = part.id == sessionID ? offset + minLine : Int.max
                }
            } else {
                cursor = nil
            }
            let result = try AgentHandoffJSONLReader.read(path: part?.transcript.transcriptPath ?? filePath, resuming: resuming?.readResult, validateRetainedState: { try parser.validateRetainedState() }) { lineNumber, lineData in
                let line = offset + lineNumber
                try parser.consume(lineNumber: line, lineData: lineData, overrideRecord: overrides[line], cursor: cursor)
            }
            try cursor?.finish()
            return result
        }
        for part in chain.dropLast() {
            let prefix = try read(part)
            prefixes.append(prefix)
            offset += prefix.totalLines
        }
        let readResult = try read(chain.last)
        // Unfinished tools are presentation entries, not committed parser state.
        // Their later result must replace them rather than leave a duplicate.
        let checkpoint = parser
        let items = try parser.finish()
        return TranscriptPassResult(readResult: readResult, prefixes: prefixes, items: items, malformedLines: parser.malformedLines, maxStepIndex: parser.maxStepIndex, truncationRequests: parser.truncationRequests, checkpoint: checkpoint)
    }

    private struct Parser: Sendable {
        var sessionID: String
        var minLine: Int
        let unrecoveredLines: Set<Int>
        let budget: AgentHandoffExportBudget
        let collectTruncations: Bool
        var emitted: [EmittedItem] = []
        var nextOrder = 0
        var malformedLines = 0
        var inExplicitTurn = false
        var currentTurnID: String?
        var pendingCommands: [PendingCommand] = []
        var resolvedCommandIDs = Set<String>()
        var pendingEdits: [PendingFileEdit] = []
        var resolvedEditIDs = Set<String>()
        var pendingBatchToolCalls: [PendingBatchToolCall] = []
        var batchHasTruncatedToolCalls = false
        var maxStepIndex: Int64 = -1
        var truncationRequests: [Int: TruncationRequest] = [:]

        func validateRetainedState() throws {
            var retained = budget
            for entry in emitted {
                try retained.add(entry.item)
            }
            try retained.addRecords(pendingCommands.count + pendingEdits.count + pendingBatchToolCalls.count)
            try retained.addRecords(resolvedCommandIDs.count + resolvedEditIDs.count + truncationRequests.count)
            for command in pendingCommands {
                try retained.add(command.id)
                try retained.add(command.sessionID)
                try retained.add(command.callID)
                try retained.add(command.command)
                try retained.add(command.turnID)
            }
            for edit in pendingEdits {
                try retained.add(edit.id)
                try retained.add(edit.sessionID)
                try retained.add(edit.callID)
                try retained.add(edit.toolName)
                try retained.add(edit.path)
                try retained.add(edit.turnID)
            }
            for call in pendingBatchToolCalls {
                switch call {
                case let .command(id),
                     let .fileEdit(id): try retained.add(id)
                case .other: break
                }
            }
            for id in resolvedCommandIDs {
                try retained.add(id)
            }
            for id in resolvedEditIDs {
                try retained.add(id)
            }
            for request in truncationRequests.values {
                try retained.add(request.type)
                try retained.addRecords(request.fields.count)
                for field in request.fields {
                    try retained.add(field)
                }
            }
        }

        func annotateIfUnrecovered(lineNumber: Int, text: String, status: String?) -> (String, String?) {
            guard unrecoveredLines.contains(lineNumber) else { return (text, status) }
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            let markedText = trimmed.isEmpty ? "[truncated in source transcript]" : "\(trimmed)\n[truncated in source transcript]"
            let markedStatus = (status == "failed") ? status : "truncated"
            return (markedText, markedStatus)
        }

        mutating func appendItem(
            lineNumber: Int,
            id: String,
            origin: String? = nil,
            kind: AgentHandoffItem.Kind,
            role: AgentHandoffItem.Role,
            text: String,
            timestamp: Date?,
            turnID: String?,
            exitCode: Int? = nil,
            filePaths: [String]? = nil,
            status: String? = nil
        ) {
            guard lineNumber > minLine else { return }
            let (finalText, finalStatus) = annotateIfUnrecovered(lineNumber: lineNumber, text: text, status: status)
            let trimmed = finalText.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return }
            nextOrder += 1
            emitted.append(EmittedItem(
                lineNumber: lineNumber,
                order: nextOrder,
                item: AgentHandoffItem(
                    id: id,
                    sequence: nextOrder,
                    kind: kind,
                    role: role,
                    text: trimmed,
                    timestamp: timestamp,
                    nativeTurnID: turnID,
                    sourcePluginID: AntigravityPluginCore.pluginID,
                    sourceConversationID: origin ?? sessionID,
                    exitCode: exitCode,
                    filePaths: filePaths,
                    status: finalStatus
                )
            ))
        }

        mutating func consume(lineNumber: Int, lineData: Data, overrideRecord: [String: Any]?, cursor: AntigravityForkHistory.Cursor?) throws {
            guard let compactRecord = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any] else {
                if cursor != nil {
                    throw AntigravityForkHistory.missing
                }
                malformedLines += 1
                return
            }
            let record = overrideRecord ?? compactRecord
            guard let type = record["type"] as? String else {
                if cursor != nil {
                    throw AntigravityForkHistory.missing
                }
                return
            }
            let stepIndex = record["step_index"] as? Int
            if let cursor, try !cursor.includes(record, type: type, index: stepIndex, recovering: collectTruncations, inExplicitTurn: inExplicitTurn) {
                return
            }
            if let stepIndex, Int64(stepIndex) > maxStepIndex {
                maxStepIndex = Int64(stepIndex)
            }
            let stepLabel = stepIndex.map { "step-\($0)" } ?? "line-\(lineNumber)"
            let timestamp = AgentTurnActivity.parseTimestamp(record["created_at"] as? String)
            let truncatedFields = collectTruncations ? AntigravityContextExporter.extractTruncatedFields(from: compactRecord) : []

            switch type {
            case "USER_INPUT":
                let source = record["source"] as? String
                if source == "SYSTEM_SDK" {
                    // Hook/system context stays inside the active explicit turn.
                    return
                }
                guard source == "USER_EXPLICIT", let index = stepIndex, index >= 0 else {
                    // USER_IMPLICIT subagent turns stay isolated from root history.
                    inExplicitTurn = false
                    pendingBatchToolCalls.removeAll()
                    batchHasTruncatedToolCalls = false
                    return
                }
                inExplicitTurn = true
                currentTurnID = "step-\(index)"
                pendingBatchToolCalls.removeAll()
                batchHasTruncatedToolCalls = false
                if collectTruncations, truncatedFields.contains("content") {
                    truncationRequests[lineNumber] = TruncationRequest(stepIndex: stepIndex, type: type, fields: ["content"])
                }
                let rawContent = record["content"] as? String ?? ""
                let text = AntigravityContextExporter.unwrapUserRequest(rawContent)
                appendItem(
                    lineNumber: lineNumber,
                    id: "step-\(index)",
                    kind: .userMessage,
                    role: .user,
                    text: text,
                    timestamp: timestamp,
                    turnID: currentTurnID
                )

            case "PLANNER_RESPONSE":
                guard inExplicitTurn else { return }
                let status = record["status"] as? String
                if status == "ERROR" || status == "FAILED" {
                    let relevant = truncatedFields.intersection(["error", "content"])
                    if collectTruncations, !relevant.isEmpty {
                        truncationRequests[lineNumber] = TruncationRequest(stepIndex: stepIndex, type: type, fields: relevant)
                    }
                    if let message = (record["error"] as? String) ?? (record["content"] as? String) {
                        appendItem(
                            lineNumber: lineNumber,
                            id: stepLabel,
                            kind: .error,
                            role: .assistant,
                            text: message,
                            timestamp: timestamp,
                            turnID: currentTurnID,
                            status: "failed"
                        )
                    }
                    return
                }
                guard status == "DONE" else { return }
                pendingBatchToolCalls.removeAll()
                batchHasTruncatedToolCalls = collectTruncations && truncatedFields.contains("tool_calls")
                let relevant = truncatedFields.intersection(["content", "tool_calls"])
                if collectTruncations, !relevant.isEmpty {
                    truncationRequests[lineNumber] = TruncationRequest(stepIndex: stepIndex, type: type, fields: relevant)
                }
                let toolCalls = record["tool_calls"] as? [[String: Any]] ?? []
                if toolCalls.isEmpty, let content = record["content"] as? String {
                    appendItem(
                        lineNumber: lineNumber,
                        id: stepLabel,
                        kind: .assistantMessage,
                        role: .assistant,
                        text: content,
                        timestamp: timestamp,
                        turnID: currentTurnID
                    )
                }
                for (index, tool) in toolCalls.enumerated() {
                    guard let name = tool["name"] as? String else {
                        pendingBatchToolCalls.append(.other)
                        continue
                    }
                    let args = AntigravityContextExporter.toolArguments(from: tool)
                    let toolItemID = "\(stepLabel)-tool-\(index)"
                    let callID = (tool["id"] as? String) ?? (tool["call_id"] as? String)
                    if fileEditTools.contains(name) {
                        if let path = AntigravityContextExporter.extractFilePath(from: args) {
                            pendingEdits.append(PendingFileEdit(
                                id: toolItemID,
                                sessionID: sessionID,
                                callID: callID,
                                toolName: name,
                                path: path,
                                timestamp: timestamp,
                                turnID: currentTurnID,
                                lineNumber: lineNumber
                            ))
                            pendingBatchToolCalls.append(.fileEdit(toolItemID))
                        } else {
                            pendingBatchToolCalls.append(.other)
                        }
                    } else if name == "run_command" {
                        let command = (args["CommandLine"] as? String)
                            ?? (args["command"] as? String)
                            ?? "(run_command)"
                        pendingCommands.append(PendingCommand(
                            id: toolItemID,
                            sessionID: sessionID,
                            callID: callID,
                            command: command,
                            timestamp: timestamp,
                            turnID: currentTurnID,
                            lineNumber: lineNumber
                        ))
                        pendingBatchToolCalls.append(.command(toolItemID))
                    } else {
                        pendingBatchToolCalls.append(.other)
                    }
                }

            case "TOOL_RESPONSE",
                 "COMMAND_OUTPUT",
                 "GENERIC":
                guard inExplicitTurn else { return }
                let recordStatus = record["status"] as? String
                let isError = recordStatus == "ERROR"
                    || recordStatus == "FAILED"
                    || (record["is_error"] as? Bool) == true
                    || (record["error"] as? String)?.isEmpty == false
                let toolName = (record["tool_name"] as? String) ?? (record["name"] as? String)
                let callID = (record["tool_call_id"] as? String) ?? (record["call_id"] as? String)
                var matchedCommandIndex = AntigravityContextExporter.matchPendingCommand(
                    pendingCommands,
                    callID: callID,
                    toolName: toolName,
                    currentTurnID: currentTurnID,
                    resolved: resolvedCommandIDs
                )
                var matchedEditIndex = matchedCommandIndex == nil ? AntigravityContextExporter.matchPendingEdit(
                    pendingEdits,
                    callID: callID,
                    toolName: toolName,
                    currentTurnID: currentTurnID,
                    resolved: resolvedEditIDs
                ) : nil
                // Real agy 1.5.x emits positional `GENERIC` tool outputs without `tool_name` or `call_id`
                // directly following the originating `PLANNER_RESPONSE.tool_calls` array.
                if matchedCommandIndex == nil, matchedEditIndex == nil, callID == nil, toolName == nil, !pendingBatchToolCalls.isEmpty {
                    switch pendingBatchToolCalls.removeFirst() {
                    case let .command(id):
                        matchedCommandIndex = pendingCommands.firstIndex { !resolvedCommandIDs.contains($0.id) && $0.id == id }
                    case let .fileEdit(id):
                        matchedEditIndex = pendingEdits.firstIndex { !resolvedEditIDs.contains($0.id) && $0.id == id }
                    case .other:
                        break
                    }
                }
                if let matchedIndex = matchedCommandIndex {
                    let relevant = truncatedFields.intersection(["content", "output"])
                    if collectTruncations, !relevant.isEmpty {
                        truncationRequests[lineNumber] = TruncationRequest(stepIndex: stepIndex, type: type, fields: relevant)
                    }
                    let pending = pendingCommands[matchedIndex]
                    resolvedCommandIDs.insert(pending.id)
                    let output = (record["content"] as? String) ?? (record["output"] as? String)
                    let exitCode = (record["exit_code"] as? Int)
                        ?? (record["exitCode"] as? Int)
                        ?? AntigravityContextExporter.parseExitCode(in: output)
                    let itemStatus: String? = if isError {
                        "failed"
                    } else if recordStatus == "RUNNING" {
                        "incomplete"
                    } else if let exitCode {
                        exitCode == 0 ? "completed" : "failed"
                    } else {
                        nil
                    }
                    appendItem(
                        lineNumber: lineNumber,
                        id: pending.id,
                        origin: pending.sessionID,
                        kind: .commandExecution,
                        role: .assistant,
                        text: AgentHandoffItem.commandExecutionText(
                            command: pending.command,
                            exitCode: exitCode,
                            output: output
                        ),
                        timestamp: timestamp ?? pending.timestamp,
                        turnID: pending.turnID ?? currentTurnID,
                        exitCode: exitCode,
                        status: itemStatus
                    )
                } else if let matchedEdit = matchedEditIndex {
                    let relevant = truncatedFields.intersection(["error"])
                    if collectTruncations, !relevant.isEmpty {
                        truncationRequests[lineNumber] = TruncationRequest(stepIndex: stepIndex, type: type, fields: relevant)
                    }
                    let pending = pendingEdits[matchedEdit]
                    resolvedEditIDs.insert(pending.id)
                    let itemStatus = if isError {
                        "failed"
                    } else if recordStatus == "RUNNING" {
                        "incomplete"
                    } else {
                        "completed"
                    }
                    appendItem(
                        lineNumber: lineNumber,
                        id: pending.id,
                        origin: pending.sessionID,
                        kind: .fileChange,
                        role: .assistant,
                        text: AgentHandoffItem.fileChangeText(paths: [pending.path]),
                        timestamp: timestamp ?? pending.timestamp,
                        turnID: pending.turnID ?? currentTurnID,
                        filePaths: [pending.path],
                        status: itemStatus
                    )
                } else if collectTruncations, toolName == "run_command" || batchHasTruncatedToolCalls {
                    // A truncated PLANNER_RESPONSE tool_calls block may resolve on pass 2;
                    // capture truncated responses now so pass 2 has full output.
                    let relevant = truncatedFields.intersection(["content", "output", "error"])
                    if !relevant.isEmpty {
                        truncationRequests[lineNumber] = TruncationRequest(stepIndex: stepIndex, type: type, fields: relevant)
                    }
                }

            case "ERROR":
                guard inExplicitTurn else { return }
                let relevant = truncatedFields.intersection(["error", "content"])
                if collectTruncations, !relevant.isEmpty {
                    truncationRequests[lineNumber] = TruncationRequest(stepIndex: stepIndex, type: type, fields: relevant)
                }
                let message = (record["error"] as? String) ?? (record["content"] as? String)
                if let message {
                    appendItem(
                        lineNumber: lineNumber,
                        id: stepLabel,
                        kind: .error,
                        role: .assistant,
                        text: message,
                        timestamp: timestamp,
                        turnID: currentTurnID,
                        status: "failed"
                    )
                }

            default:
                if inExplicitTurn, record["status"] as? String == "ERROR" {
                    let relevant = truncatedFields.intersection(["error", "content"])
                    if collectTruncations, !relevant.isEmpty {
                        truncationRequests[lineNumber] = TruncationRequest(stepIndex: stepIndex, type: type, fields: relevant)
                    }
                    if let message = (record["error"] as? String) ?? (record["content"] as? String) {
                        appendItem(
                            lineNumber: lineNumber,
                            id: stepLabel,
                            kind: .error,
                            role: .assistant,
                            text: message,
                            timestamp: timestamp,
                            turnID: currentTurnID,
                            status: "failed"
                        )
                    }
                }
            }
        }

        mutating func finish() throws -> [AgentHandoffItem] {
            // Preserve unresolved commands and edits at their original chronological position.
            for pending in pendingCommands where !resolvedCommandIDs.contains(pending.id) {
                appendItem(
                    lineNumber: pending.lineNumber,
                    id: pending.id,
                    origin: pending.sessionID,
                    kind: .commandExecution,
                    role: .assistant,
                    text: AgentHandoffItem.commandExecutionText(command: pending.command, exitCode: nil, output: nil),
                    timestamp: pending.timestamp,
                    turnID: pending.turnID,
                    status: "incomplete"
                )
            }
            for pending in pendingEdits where !resolvedEditIDs.contains(pending.id) {
                appendItem(
                    lineNumber: pending.lineNumber,
                    id: pending.id,
                    origin: pending.sessionID,
                    kind: .fileChange,
                    role: .assistant,
                    text: AgentHandoffItem.fileChangeText(paths: [pending.path]),
                    timestamp: pending.timestamp,
                    turnID: pending.turnID,
                    filePaths: [pending.path],
                    status: "incomplete"
                )
            }

            try validateRetainedState()
            emitted.sort { lhs, rhs in
                if lhs.lineNumber != rhs.lineNumber {
                    return lhs.lineNumber < rhs.lineNumber
                }
                return lhs.order < rhs.order
            }

            return emitted.enumerated().map { $1.item.withSequence($0 + 1) }
        }
    }

    private static func extractTruncatedFields(from record: [String: Any]) -> Set<String> {
        guard let list = record["truncated_fields"] as? [String], !list.isEmpty else {
            return []
        }
        return Set(list)
    }

    private static func loadFullTranscriptOverrides(
        reads: [AgentHandoffJSONLReader.Result],
        requests: [Int: TruncationRequest],
        verifiedSummary: AntigravityVerifiedTranscript?,
        budget: AgentHandoffExportBudget
    ) throws -> (overrides: [Int: [String: Any]], unrecovered: Set<Int>) {
        var overrides: [Int: [String: Any]] = [:]
        var retained = budget
        var offset = 0
        for read in reads {
            defer { offset += read.totalLines }
            guard requests.keys.contains(where: { $0 > offset && $0 <= offset + read.totalLines }) else { continue }
            let fullURL = URL(fileURLWithPath: read.evidence.path)
                .deletingLastPathComponent()
                .appendingPathComponent("transcript_full.jsonl")
            let fullPath = fullURL.path

            var linkStat = stat()
            if lstat(fullPath, &linkStat) != 0 {
                if errno == ENOENT {
                    continue
                }
                throw AgentHandoffExportError("Could not inspect the Antigravity full transcript file.")
            }
            if (linkStat.st_mode & S_IFMT) == S_IFLNK {
                throw AgentHandoffExportError("The Antigravity full transcript cannot be a symbolic link.")
            }
            if let baseRootPath = verifiedSummary?.baseRootPath {
                let resolvedFull = fullURL.resolvingSymlinksInPath().path
                guard resolvedFull.hasPrefix(baseRootPath + "/") else {
                    throw AgentHandoffExportError("Antigravity full transcript path escapes its configuration directory.")
                }
            }

            _ = try AgentHandoffJSONLReader.read(path: fullPath) { localLine, lineData in
                guard localLine <= read.totalLines else { return }
                let lineNumber = offset + localLine
                guard let request = requests[lineNumber] else { return }
                guard let record = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any] else { return }
                guard record["type"] as? String == request.type else { return }
                if let expectedStep = request.stepIndex, (record["step_index"] as? Int) != expectedStep {
                    return
                }
                guard extractTruncatedFields(from: record).intersection(request.fields).isEmpty else {
                    return
                }
                try retained.addJSON(record)
                overrides[lineNumber] = record
            }
        }
        let unrecovered = Set(requests.keys).subtracting(overrides.keys)
        return (overrides, unrecovered)
    }

    static func unwrapUserRequest(_ content: String) -> String {
        let prefix = "<USER_REQUEST>\n"
        let suffix = "\n</USER_REQUEST>"
        if content.hasPrefix(prefix), let end = content.range(of: suffix, options: .backwards) {
            return String(content[content.index(content.startIndex, offsetBy: prefix.count)..<end.lowerBound])
        }
        return content
    }

    static func toolArguments(from tool: [String: Any]) -> [String: Any] {
        if let args = tool["args"] as? [String: Any] {
            return args
        }
        if let args = tool["arguments"] as? [String: Any] {
            return args
        }
        if
            let raw = (tool["args"] as? String) ?? (tool["arguments"] as? String),
            let data = raw.data(using: .utf8),
            let parsed = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            return parsed
        }
        return [:]
    }

    private static func extractFilePath(from args: [String: Any]) -> String? {
        for key in ["Path", "TargetFile", "path", "file_path"] {
            if let value = args[key] as? String, !value.isEmpty {
                return value
            }
        }
        return nil
    }

    private static func matchPendingCommand(
        _ pending: [PendingCommand],
        callID: String?,
        toolName: String?,
        currentTurnID: String?,
        resolved: Set<String>
    ) -> Int? {
        if let callID, !callID.isEmpty {
            return pending.firstIndex { !resolved.contains($0.id) && $0.callID == callID }
        }
        guard toolName == "run_command" else { return nil }
        return pending.firstIndex { !resolved.contains($0.id) && $0.turnID == currentTurnID }
    }

    private static func matchPendingEdit(
        _ pending: [PendingFileEdit],
        callID: String?,
        toolName: String?,
        currentTurnID: String?,
        resolved: Set<String>
    ) -> Int? {
        if let callID, !callID.isEmpty {
            return pending.firstIndex { !resolved.contains($0.id) && $0.callID == callID }
        }
        guard let toolName, fileEditTools.contains(toolName) else { return nil }
        return pending.firstIndex { !resolved.contains($0.id) && $0.toolName == toolName && $0.turnID == currentTurnID }
    }

    private static func parseExitCode(in output: String?) -> Int? {
        guard let output else { return nil }
        if let match = output.firstMatch(of: #/(?i)(?:exit code|exited with code)[:\s]+(-?\d+)/#) {
            return Int(match.output.1)
        }
        return nil
    }

    private static func parseLineCursor(_ cursor: String?) throws -> Int {
        guard let cursor else { return 0 }
        guard cursor.hasPrefix("line:"), let line = Int(cursor.dropFirst(5)), line > 0 else {
            throw AgentHandoffExportError("Invalid Antigravity handoff cursor '\(cursor)'.")
        }
        return line
    }
}

extension AntigravityPluginCore: AgentChatHistoryProviding {
    public func exportChatHistory(sessionID: String, projectPath _: String, invocation: AgentResumeInvocation?) async throws -> AgentHandoffExport {
        let located = try await liveHistory(sessionID: sessionID, invocation: invocation)
        // This snapshot is display-only. Supplying an idle summary here would
        // incorrectly prevent reading public output while the Agent works.
        return try await chatHistory.export(sessionID: sessionID, filePath: located.transcriptPath)
    }

    public func exportHandoffHistory(
        sessionID: String,
        projectPath _: String,
        invocation: AgentResumeInvocation?,
        afterCursor: String?
    ) async throws -> AgentHandoffExport {
        guard UUID(uuidString: sessionID) != nil else {
            throw AgentHandoffExportError("Invalid Antigravity conversation ID.")
        }
        guard invocation?.configurationRoots["ANTIGRAVITY_APP_DATA_DIR"] == nil else {
            throw AgentHandoffExportError("Custom Antigravity app-data directories are not supported for automatic handoff.")
        }
        let configuredRoot = invocation?.configurationRoots["ANTIGRAVITY_GEMINI_DIR"]?.trimmingCharacters(in: .whitespacesAndNewlines)
        let root = (configuredRoot?.isEmpty == false)
            ? configuredRoot!
            : FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".gemini").path
        @Dependency(AntigravityTranscriptClient.self) var transcripts
        let verified = try await transcripts.locateIdleTranscript(root, sessionID)
        return try await Self.readHandoffHistory(sessionID: sessionID, verified: verified, afterCursor: afterCursor)
    }

    @concurrent
    private nonisolated static func readHandoffHistory(sessionID: String, verified: AntigravityVerifiedTranscript, afterCursor: String?) async throws -> AgentHandoffExport {
        try Task.checkCancellation()
        return try AntigravityContextExporter.export(sessionID: sessionID, filePath: verified.transcriptPath, afterCursor: afterCursor, verifiedSummary: verified)
    }

    public func chatSource(sessionID: String, invocation: AgentResumeInvocation?) async throws -> AgentChatSource {
        let located = try await liveHistory(sessionID: sessionID, invocation: invocation)
        return AntigravityContextExporter.chatSource(location: located)
    }

    private func liveHistory(sessionID: String, invocation: AgentResumeInvocation?) async throws -> AntigravityVerifiedTranscript {
        guard invocation?.configurationRoots["ANTIGRAVITY_APP_DATA_DIR"] == nil else {
            throw AgentHandoffExportError("Custom Antigravity app-data directories are not supported for native chat.")
        }
        let root = invocation?.configurationRoots["ANTIGRAVITY_GEMINI_DIR"] ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".gemini").path
        @Dependency(AntigravityTranscriptClient.self) var transcripts
        return try await transcripts.locateLiveTranscript(root, sessionID)
    }
}

extension AntigravityContextExporter {
    static func chatSource(location: AntigravityVerifiedTranscript) -> AgentChatSource {
        let directory = URL(fileURLWithPath: location.transcriptPath).deletingLastPathComponent()
        return AgentChatSource(
            path: location.transcriptPath,
            root: location.baseRootPath ?? directory.path,
            projectionVersion: 3,
            fullPath: directory.appendingPathComponent("transcript_full.jsonl").path
        ) { data in
            guard
                let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                let type = json["type"] as? String else { throw AgentChatSourceError.malformed }
            let index = json["step_index"] as? Int
            let content = json["content"] as? String
            let fields = extractTruncatedFields(from: json)
            var record = AgentChatRecord(stepKey: index.map { "\($0):\(type)" })
            switch type {
            case "USER_INPUT":
                let source = json["source"] as? String
                if source == "SYSTEM_SDK" {
                    return nil
                }
                guard source == "USER_EXPLICIT", let index, index >= 0 else { return .init(barrier: true) }
                record.input = unwrapUserRequest(content ?? "")
                record.inputDate = AgentTurnActivity.parseTimestamp(json["created_at"] as? String)
                record.nativeID = "step-\(index)"
                record.turnID = record.nativeID
                record.truncated = fields.contains("content")
            case "PLANNER_RESPONSE",
                 "ERROR":
                let status = json["status"] as? String
                if type == "ERROR" || status == "ERROR" || status == "FAILED" {
                    record.parts = [.issue(json["error"] as? String ?? content ?? "The native turn failed.")]
                    record.truncated = !fields.isDisjoint(with: ["error", "content"])
                    return record
                }
                guard status == "DONE" else { return nil }
                let tools = json["tool_calls"] as? [[String: Any]] ?? []
                record.truncated = fields.contains("tool_calls") || (tools.isEmpty && fields.contains("content"))
                if tools.isEmpty, let content {
                    record.parts = [.reply(content)]
                }
                record.startsBatch = !tools.isEmpty
                for tool in tools {
                    let args = toolArguments(from: tool)
                    let name = tool["name"] as? String ?? ""
                    let command = name == "run_command" ? (args["CommandLine"] as? String ?? args["command"] as? String ?? "(run_command)") : nil
                    let path = fileEditTools.contains(name) ? extractFilePath(from: args) : nil
                    record.parts.append(.call(id: tool["id"] as? String ?? tool["call_id"] as? String, name: name, command: command, path: path))
                }
            case "TOOL_RESPONSE",
                 "COMMAND_OUTPUT",
                 "GENERIC":
                let output = content ?? json["output"] as? String
                let exit = json["exit_code"] as? Int ?? json["exitCode"] as? Int ?? parseExitCode(in: output)
                record.parts = [.result(
                    id: json["tool_call_id"] as? String ?? json["call_id"] as? String,
                    name: json["tool_name"] as? String ?? json["name"] as? String,
                    exit: exit,
                    text: output
                )]
                record.truncated = !fields.isDisjoint(with: ["content", "output", "error"])
            default: return nil
            }
            return record
        }
    }
}
