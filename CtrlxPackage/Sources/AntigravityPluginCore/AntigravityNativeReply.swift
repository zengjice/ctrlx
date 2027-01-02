import CSQLite
import CtrlxNetworking
import CtrlxPluginProtocol
import Darwin
import Dependencies
import DependenciesMacros
import Foundation
import Synchronization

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
    static let liveValue = liveCached(cache: .shared)
    static let testValue = Self(read: { _, _, _ in nil })

    static func liveCached(cache: AntigravityNativeReplyCache = .init()) -> Self {
        Self(
            read: { id, turn, path in try AntigravityNativeReplyReader.read(id: id, turn: turn, path: path, cache: cache) },
            readAllowingActive: { id, turn, path in
                try AntigravityNativeReplyReader.read(id: id, turn: turn, path: path, allowActive: true, cache: cache)
            }
        )
    }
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

/// Thread-safe handle pool and stat-gated parsed transcript tail cache shared by
/// both async `AntigravityNativeReplyClient` lookups and synchronous workflow
/// pre-submission checks (`isActiveBackgroundTurnUnchangedSync`).
///
/// Connections are checked out exclusively for the duration of one read (no lock
/// is ever held across SQLite or disk I/O), capped in count and idle lifetime,
/// validated against file `(dev, ino)`, and dropped immediately on contention or
/// error. Every call still runs live summary, omitted-step, active-work, and
/// pre/post consistency checks.
final class AntigravityNativeReplyCache: Sendable {
    static let shared = AntigravityNativeReplyCache()

    struct Metrics: Equatable, Sendable {
        var summaryDatabaseOpens = 0
        var nativeStepsDatabaseOpens = 0
        var transcriptReads = 0
    }

    struct FileIdentity: Equatable, Sendable {
        let device: dev_t
        let inode: ino_t

        static func readStat(path: String) -> Self? {
            var info = stat()
            guard stat(path, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else { return nil }
            return Self(device: info.st_dev, inode: info.st_ino)
        }

        static func readOwnedRegularLstat(path: String) -> Self? {
            var info = stat()
            guard
                lstat(path, &info) == 0,
                (info.st_mode & S_IFMT) == S_IFREG,
                info.st_uid == getuid() else {
                return nil
            }
            return Self(device: info.st_dev, inode: info.st_ino)
        }
    }

    struct TranscriptStamp: Equatable, Sendable {
        let device: dev_t
        let inode: ino_t
        let size: off_t
        let modifiedSeconds: Int
        let modifiedNanoseconds: Int
        let changedSeconds: Int
        let changedNanoseconds: Int

        static func read(path: String) -> Self? {
            var info = stat()
            guard stat(path, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else { return nil }
            return Self(
                device: info.st_dev,
                inode: info.st_ino,
                size: info.st_size,
                modifiedSeconds: info.st_mtimespec.tv_sec,
                modifiedNanoseconds: info.st_mtimespec.tv_nsec,
                changedSeconds: info.st_ctimespec.tv_sec,
                changedNanoseconds: info.st_ctimespec.tv_nsec
            )
        }
    }

    struct ParsedLine: Sendable {
        let step: Int
        let type: String
        let source: String?
        let isCompletePlannerReply: Bool
        let content: String?
    }

    final class SummaryHandle: @unchecked Sendable {
        let path: String
        let identity: FileIdentity
        let connection: OpaquePointer
        var lastUsed: ContinuousClock.Instant
        private var summaryStmt: OpaquePointer?
        private var schemaVersionStmt: OpaquePointer?
        private var cachedSchemaVersion: Int64?
        private var cachedColumns: Set<String> = []

        init?(path: String, identity: FileIdentity, now: ContinuousClock.Instant) {
            var db: OpaquePointer?
            guard sqlite3_open_v2(path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_NOMUTEX, nil) == SQLITE_OK, let db else {
                if let db {
                    sqlite3_close(db)
                }
                return nil
            }
            sqlite3_busy_timeout(db, 50)
            guard sqlite3_exec(db, "PRAGMA query_only=ON", nil, nil, nil) == SQLITE_OK else {
                sqlite3_close(db)
                return nil
            }
            var schemaStmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, "PRAGMA schema_version", -1, &schemaStmt, nil) == SQLITE_OK, let schemaStmt else {
                sqlite3_close(db)
                return nil
            }
            self.path = path
            self.identity = identity
            self.connection = db
            self.lastUsed = now
            self.schemaVersionStmt = schemaStmt
        }

        deinit {
            if let summaryStmt {
                sqlite3_finalize(summaryStmt)
            }
            if let schemaVersionStmt {
                sqlite3_finalize(schemaVersionStmt)
            }
            sqlite3_close(connection)
        }

        func preparedSummaryStatement() -> OpaquePointer? {
            if let summaryStmt {
                return summaryStmt
            }
            var statement: OpaquePointer?
            guard
                sqlite3_prepare_v2(
                    connection,
                    "SELECT status,not_fully_idle,step_count,last_modified_time FROM conversation_summaries WHERE conversation_id=?",
                    -1,
                    &statement,
                    nil
                ) == SQLITE_OK, let statement else { return nil }
            summaryStmt = statement
            return statement
        }

        func summaryTableColumns() -> (columns: Set<String>, transientError: Bool) {
            guard let schemaVersionStmt else { return ([], true) }
            sqlite3_reset(schemaVersionStmt)
            defer { sqlite3_reset(schemaVersionStmt) }
            let rc = sqlite3_step(schemaVersionStmt)
            guard rc == SQLITE_ROW else {
                return ([], AntigravityNativeReplyReader.isTransientSQLiteCode(rc))
            }
            let version = sqlite3_column_int64(schemaVersionStmt, 0)
            if cachedSchemaVersion == version {
                return (cachedColumns, false)
            }
            var columns: Set<String> = []
            var pragmaStmt: OpaquePointer?
            let prepRC = sqlite3_prepare_v2(connection, "PRAGMA table_info(conversation_summaries)", -1, &pragmaStmt, nil)
            guard prepRC == SQLITE_OK, let pragmaStmt else {
                return ([], AntigravityNativeReplyReader.isTransientSQLiteCode(prepRC))
            }
            defer { sqlite3_finalize(pragmaStmt) }
            while true {
                let stepRC = sqlite3_step(pragmaStmt)
                if stepRC == SQLITE_ROW {
                    if let namePtr = sqlite3_column_text(pragmaStmt, 1) {
                        columns.insert(String(cString: namePtr))
                    }
                } else if stepRC == SQLITE_DONE {
                    cachedSchemaVersion = version
                    cachedColumns = columns
                    return (columns, false)
                } else {
                    return ([], AntigravityNativeReplyReader.isTransientSQLiteCode(stepRC))
                }
            }
        }
    }

    final class NativeStepsHandle: @unchecked Sendable {
        let path: String
        let identity: FileIdentity
        let connection: OpaquePointer
        var lastUsed: ContinuousClock.Instant
        private var stepsRangeStmt: OpaquePointer?
        private var activeStepStmt: OpaquePointer?

        init?(path: String, identity: FileIdentity, now: ContinuousClock.Instant, statusOut: inout Int32) {
            var db: OpaquePointer?
            var opened = sqlite3_open_v2(path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_NOMUTEX, nil)
            if opened != SQLITE_OK {
                if let failed = db {
                    sqlite3_close(failed)
                    db = nil
                }
                if AntigravityNativeReplyReader.isTransientSQLiteCode(opened) {
                    statusOut = opened
                    return nil
                }
                opened = sqlite3_open_v2(path, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX, nil)
            }
            guard opened == SQLITE_OK, let db else {
                if let db {
                    sqlite3_close(db)
                }
                statusOut = opened
                return nil
            }
            sqlite3_busy_timeout(db, 50)
            let pragmaRC = sqlite3_exec(db, "PRAGMA query_only=ON", nil, nil, nil)
            guard pragmaRC == SQLITE_OK else {
                sqlite3_close(db)
                statusOut = pragmaRC
                return nil
            }
            statusOut = SQLITE_OK
            self.path = path
            self.identity = identity
            self.connection = db
            self.lastUsed = now
        }

        deinit {
            if let activeStepStmt {
                sqlite3_finalize(activeStepStmt)
            }
            if let stepsRangeStmt {
                sqlite3_finalize(stepsRangeStmt)
            }
            sqlite3_close(connection)
        }

        func preparedStepsRangeStatement() -> (statement: OpaquePointer?, rc: Int32) {
            if let stepsRangeStmt {
                return (stepsRangeStmt, SQLITE_OK)
            }
            var statement: OpaquePointer?
            let rc = sqlite3_prepare_v2(connection, "SELECT idx, step_type, status FROM steps WHERE idx >= ?1 AND idx <= ?2", -1, &statement, nil)
            if rc == SQLITE_OK, let statement {
                stepsRangeStmt = statement
                return (statement, SQLITE_OK)
            }
            if let statement {
                sqlite3_finalize(statement)
            }
            return (nil, rc)
        }

        func preparedActiveStepStatement() -> OpaquePointer? {
            if let activeStepStmt {
                return activeStepStmt
            }
            var statement: OpaquePointer?
            guard sqlite3_prepare_v2(connection, "SELECT 1 FROM steps WHERE status IN (1, 2) LIMIT 1", -1, &statement, nil) == SQLITE_OK, let statement else {
                return nil
            }
            activeStepStmt = statement
            return statement
        }
    }

    private struct CachedTranscript {
        let stamp: TranscriptStamp
        let lines: [ParsedLine]
    }

    private struct State {
        var generation: UInt64 = 0
        var summaryHandles: [String: SummaryHandle] = [:]
        var transcripts: [String: CachedTranscript] = [:]
        var metrics = Metrics()
    }

    private static let maxCachedHandles = 8
    private static let maxCachedTranscripts = 64

    private let idleTTL: Duration
    private let now: @Sendable () -> ContinuousClock.Instant
    private let state = Mutex(State())

    /// `idleTTL` performs lazy handle eviction on subsequent cache accesses (no
    /// background timer); `clear()` actively releases all cached handles and
    /// transcripts (called from `AntigravityPluginCore.shutdown()`).
    init(
        idleTTL: Duration = .seconds(30),
        now: @escaping @Sendable () -> ContinuousClock.Instant = { .now }
    ) {
        self.idleTTL = idleTTL
        self.now = now
    }

    func metrics() -> Metrics {
        state.withLock { $0.metrics }
    }

    func clear() {
        state.withLock { s in
            s.generation &+= 1
            s.summaryHandles.removeAll()
            s.transcripts.removeAll()
        }
    }

    func checkoutSummaryHandle(path: String) -> (handle: SummaryHandle, generation: UInt64)? {
        guard let identity = FileIdentity.readStat(path: path) else {
            state.withLock { _ = $0.summaryHandles.removeValue(forKey: path) }
            return nil
        }
        let currentTime = now()
        let checkout: (reused: SummaryHandle?, generation: UInt64) = state.withLock { s in
            pruneIdleHandles(&s, now: currentTime)
            let generation = s.generation
            guard let existing = s.summaryHandles.removeValue(forKey: path) else { return (nil, generation) }
            if existing.identity == identity {
                existing.lastUsed = currentTime
                return (existing, generation)
            }
            return (nil, generation)
        }
        if let reused = checkout.reused {
            return (reused, checkout.generation)
        }
        state.withLock { $0.metrics.summaryDatabaseOpens += 1 }
        guard let opened = SummaryHandle(path: path, identity: identity, now: currentTime) else {
            return nil
        }
        return (opened, checkout.generation)
    }

    func checkinSummaryHandle(_ handle: SummaryHandle, generation: UInt64, healthy: Bool) {
        guard healthy else { return }
        let currentTime = now()
        handle.lastUsed = currentTime
        state.withLock { s in
            guard s.generation == generation else { return }
            pruneIdleHandles(&s, now: currentTime)
            guard s.summaryHandles[handle.path] == nil else { return }
            while s.summaryHandles.count >= Self.maxCachedHandles {
                guard let oldest = s.summaryHandles.min(by: { $0.value.lastUsed < $1.value.lastUsed })?.key else { break }
                s.summaryHandles.removeValue(forKey: oldest)
            }
            s.summaryHandles[handle.path] = handle
        }
    }

    func checkoutNativeStepsHandle(url: URL) -> (handle: NativeStepsHandle?, status: Int32) {
        let path = url.path
        guard let identity = FileIdentity.readOwnedRegularLstat(path: path) else {
            return (nil, SQLITE_CANTOPEN)
        }
        let currentTime = now()
        state.withLock { $0.metrics.nativeStepsDatabaseOpens += 1 }
        var status: Int32 = SQLITE_OK
        let opened = NativeStepsHandle(path: path, identity: identity, now: currentTime, statusOut: &status)
        return (opened, status)
    }

    /// Per-conversation `conversations/<id>.db` handles are scoped to a single
    /// `read()` call and closed on return so WAL shared locks never outlive the
    /// lookup or block Antigravity's own `PRAGMA locking_mode=EXCLUSIVE` access.
    func checkinNativeStepsHandle(_: NativeStepsHandle, healthy _: Bool) { }

    func cachedTranscriptLines(path: String, stamp: TranscriptStamp) -> [ParsedLine]? {
        state.withLock { s in
            guard let cached = s.transcripts[path], cached.stamp == stamp else { return nil }
            return cached.lines
        }
    }

    func recordTranscriptRead() {
        state.withLock { $0.metrics.transcriptReads += 1 }
    }

    func storeTranscriptLines(_ lines: [ParsedLine], path: String, stamp: TranscriptStamp, generation: UInt64) {
        state.withLock { s in
            guard s.generation == generation else { return }
            if s.transcripts.count >= Self.maxCachedTranscripts, s.transcripts[path] == nil {
                s.transcripts.removeAll(keepingCapacity: true)
            }
            s.transcripts[path] = CachedTranscript(stamp: stamp, lines: lines)
        }
    }

    func invalidateTranscript(path: String) {
        state.withLock { _ = $0.transcripts.removeValue(forKey: path) }
    }

    private func pruneIdleHandles(_ s: inout State, now: ContinuousClock.Instant) {
        let expiredSummary = s.summaryHandles.compactMap { path, handle in
            handle.lastUsed.duration(to: now) >= idleTTL ? path : nil
        }
        for path in expiredSummary {
            s.summaryHandles.removeValue(forKey: path)
        }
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

    static func isTransientSQLiteCode(_ code: Int32) -> Bool {
        let base = code & 0xFF
        return base == SQLITE_BUSY || base == SQLITE_LOCKED
    }

    static func verifyOmittedNativeErrorSteps(transcriptPath: String, from low: Int, through high: Int) -> OmittedNativeErrorVerification {
        guard let databaseURL = nativeStepsDatabaseURL(forTranscriptPath: transcriptPath) else { return .invalid }
        return verifyOmittedNativeErrorSteps(databaseURL: databaseURL, from: low, through: high)
    }

    static func verifyOmittedNativeErrorSteps(
        databaseURL: URL,
        from low: Int,
        through high: Int,
        cache: AntigravityNativeReplyCache = .shared
    ) -> OmittedNativeErrorVerification {
        var handle: AntigravityNativeReplyCache.NativeStepsHandle?
        var healthy = true
        defer {
            if let handle {
                cache.checkinNativeStepsHandle(handle, healthy: healthy)
            }
        }
        return verifyOmittedNativeErrorSteps(
            databaseURL: databaseURL,
            from: low,
            through: high,
            handle: &handle,
            handleHealthy: &healthy,
            cache: cache
        )
    }

    private static func ensureNativeStepsHandle(
        databaseURL: URL,
        handle: inout AntigravityNativeReplyCache.NativeStepsHandle?,
        cache: AntigravityNativeReplyCache
    ) -> Int32 {
        if handle != nil {
            return SQLITE_OK
        }
        let result = cache.checkoutNativeStepsHandle(url: databaseURL)
        handle = result.handle
        return result.status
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
        handle: inout AntigravityNativeReplyCache.NativeStepsHandle?,
        handleHealthy: inout Bool,
        cache: AntigravityNativeReplyCache
    ) -> OmittedNativeErrorVerification {
        guard low >= 0, high >= low else { return .invalid }
        let openRC = ensureNativeStepsHandle(databaseURL: databaseURL, handle: &handle, cache: cache)
        guard openRC == SQLITE_OK, let stepsHandle = handle else {
            return isTransientSQLiteCode(openRC) ? .transientFailure : .invalid
        }
        let prepared = stepsHandle.preparedStepsRangeStatement()
        guard prepared.rc == SQLITE_OK, let statement = prepared.statement else {
            if isTransientSQLiteCode(prepared.rc) {
                handleHealthy = false
                return .transientFailure
            }
            handleHealthy = false
            return .invalid
        }
        sqlite3_reset(statement)
        sqlite3_clear_bindings(statement)
        defer {
            sqlite3_reset(statement)
            sqlite3_clear_bindings(statement)
        }
        guard
            sqlite3_bind_int64(statement, 1, Int64(low)) == SQLITE_OK,
            sqlite3_bind_int64(statement, 2, Int64(high)) == SQLITE_OK else {
            handleHealthy = false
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
                handleHealthy = false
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
        handle: inout AntigravityNativeReplyCache.NativeStepsHandle?,
        handleHealthy: inout Bool,
        cache: AntigravityNativeReplyCache
    ) -> Bool {
        guard low >= 0, high >= low else { return false }
        guard
            ensureNativeStepsHandle(databaseURL: databaseURL, handle: &handle, cache: cache) == SQLITE_OK,
            let stepsHandle = handle else {
            return false
        }
        let prepared = stepsHandle.preparedStepsRangeStatement()
        guard prepared.rc == SQLITE_OK, let statement = prepared.statement else {
            handleHealthy = false
            return false
        }
        sqlite3_reset(statement)
        sqlite3_clear_bindings(statement)
        defer {
            sqlite3_reset(statement)
            sqlite3_clear_bindings(statement)
        }
        guard
            sqlite3_bind_int64(statement, 1, Int64(low)) == SQLITE_OK,
            sqlite3_bind_int64(statement, 2, Int64(high)) == SQLITE_OK else {
            handleHealthy = false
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
                handleHealthy = false
                return false
            }
        }
    }

    private static func isConversationKilled(
        summaryHandle: AntigravityNativeReplyCache.SummaryHandle,
        summaryHealthy: inout Bool,
        conversationID id: String
    ) -> Bool {
        let tableInfo = summaryHandle.summaryTableColumns()
        if tableInfo.transientError {
            summaryHealthy = false
            return false
        }
        guard tableInfo.columns.contains("killed") else { return false }
        var killedStmt: OpaquePointer?
        let prepRC = sqlite3_prepare_v2(summaryHandle.connection, "SELECT killed FROM conversation_summaries WHERE conversation_id=?", -1, &killedStmt, nil)
        guard prepRC == SQLITE_OK, let killedStmt else {
            if isTransientSQLiteCode(prepRC) {
                summaryHealthy = false
            }
            return false
        }
        defer { sqlite3_finalize(killedStmt) }
        return id.withCString { pointer in
            guard sqlite3_bind_text(killedStmt, 1, pointer, -1, nil) == SQLITE_OK else { return false }
            let rc = sqlite3_step(killedStmt)
            if rc == SQLITE_ROW {
                return sqlite3_column_int64(killedStmt, 0) != 0
            }
            if rc != SQLITE_DONE {
                summaryHealthy = false
            }
            return false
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

    private static func hasActiveSteps(in databaseURL: URL, cache: AntigravityNativeReplyCache) -> Bool {
        let checkout = cache.checkoutNativeStepsHandle(url: databaseURL)
        guard checkout.status == SQLITE_OK, let stepsHandle = checkout.handle else { return false }
        var healthy = true
        defer { cache.checkinNativeStepsHandle(stepsHandle, healthy: healthy) }
        guard let activeStmt = stepsHandle.preparedActiveStepStatement() else {
            healthy = false
            return false
        }
        sqlite3_reset(activeStmt)
        defer { sqlite3_reset(activeStmt) }
        let rc = sqlite3_step(activeStmt)
        if rc == SQLITE_ROW {
            return true
        }
        if rc != SQLITE_DONE {
            healthy = false
        }
        return false
    }

    /// Fail-closed check matching sidecar active-work rules: when Antigravity reports
    /// `CASCADE_RUN_STATUS_IDLE` with `not_fully_idle != 0`, require positive proof of
    /// a pending/running native step, waiting step, or live active child sub-conversation
    /// (rejecting stale/fake-busy `not_fully_idle = 1` flags and killed sub-conversations).
    private static func hasConfirmedActiveWork(
        summaryHandle: AntigravityNativeReplyCache.SummaryHandle,
        summaryHealthy: inout Bool,
        conversationID id: String,
        nativeStepsDatabaseURL: URL,
        nativeStepsHandle: inout AntigravityNativeReplyCache.NativeStepsHandle?,
        nativeStepsHealthy: inout Bool,
        cache: AntigravityNativeReplyCache
    ) -> Bool {
        let tableInfo = summaryHandle.summaryTableColumns()
        if tableInfo.transientError {
            summaryHealthy = false
            return false
        }
        let columns = tableInfo.columns
        if columns.contains("has_waiting_steps") {
            var waitingStmt: OpaquePointer?
            let prepRC = sqlite3_prepare_v2(summaryHandle.connection, "SELECT has_waiting_steps FROM conversation_summaries WHERE conversation_id=?", -1, &waitingStmt, nil)
            if prepRC == SQLITE_OK, let waitingStmt {
                defer { sqlite3_finalize(waitingStmt) }
                let hasWaiting = id.withCString { pointer -> Bool in
                    guard sqlite3_bind_text(waitingStmt, 1, pointer, -1, nil) == SQLITE_OK else { return false }
                    let rc = sqlite3_step(waitingStmt)
                    if rc == SQLITE_ROW {
                        return isWaitingFlagTruthy(statement: waitingStmt, columnIndex: 0)
                    }
                    if rc != SQLITE_DONE {
                        summaryHealthy = false
                    }
                    return false
                }
                if hasWaiting {
                    return true
                }
            } else if isTransientSQLiteCode(prepRC) {
                summaryHealthy = false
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
            let prepRC = sqlite3_prepare_v2(summaryHandle.connection, sql, -1, &childStmt, nil)
            if prepRC == SQLITE_OK, let childStmt {
                defer { sqlite3_finalize(childStmt) }
                let conversationsDir = nativeStepsDatabaseURL.deletingLastPathComponent()
                let hasActiveChild = id.withCString { pointer -> Bool in
                    for index in 1...childColumns.count {
                        guard sqlite3_bind_text(childStmt, Int32(index), pointer, -1, nil) == SQLITE_OK else {
                            return false
                        }
                    }
                    while true {
                        let rc = sqlite3_step(childStmt)
                        if rc == SQLITE_ROW {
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
                                    if hasActiveSteps(in: childDBURL, cache: cache) {
                                        return true
                                    }
                                }
                            }
                        } else if rc == SQLITE_DONE {
                            break
                        } else {
                            summaryHealthy = false
                            break
                        }
                    }
                    return false
                }
                if hasActiveChild {
                    return true
                }
            } else if isTransientSQLiteCode(prepRC) {
                summaryHealthy = false
            }
        }
        guard
            ensureNativeStepsHandle(databaseURL: nativeStepsDatabaseURL, handle: &nativeStepsHandle, cache: cache) == SQLITE_OK,
            let stepsHandle = nativeStepsHandle,
            let activeStmt = stepsHandle.preparedActiveStepStatement() else {
            return false
        }
        sqlite3_reset(activeStmt)
        defer { sqlite3_reset(activeStmt) }
        let rc = sqlite3_step(activeStmt)
        if rc == SQLITE_ROW {
            return true
        }
        if rc != SQLITE_DONE {
            nativeStepsHealthy = false
        }
        return false
    }

    private static func parseTranscriptTail(at file: URL) throws -> [AntigravityNativeReplyCache.ParsedLine]? {
        let source = try FileHandle(forReadingFrom: file)
        defer { try? source.close() }
        let end = try source.seekToEnd()
        try source.seek(toOffset: end > 2_097_152 ? end - 2_097_152 : 0)
        let data = try source.read(upToCount: 2_097_153) ?? Data()
        guard data.count <= 2_097_152, data.last == 10 else { return nil }
        let rawLines = data.split(separator: 10)
        var parsed: [AntigravityNativeReplyCache.ParsedLine] = []
        parsed.reserveCapacity(rawLines.count)
        // Parse from the tail backwards and stop at the first truncated or
        // corrupt line so > 2 MiB transcripts whose seek boundary splits an
        // older JSONL line still recover intact newer turns, while any corrupt
        // line inside/after the target turn prevents `found` and fails closed.
        for line in rawLines.reversed() {
            guard
                let row = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any],
                let step = row["step_index"] as? Int,
                step >= 0,
                let type = row["type"] as? String else { break }
            let rowSource: String?
            if let rawSource = row["source"], !(rawSource is NSNull) {
                guard let parsedSource = rawSource as? String, !parsedSource.isEmpty else { break }
                rowSource = parsedSource
            } else {
                rowSource = nil
            }
            let isCompletePlannerReply: Bool
            if type == "PLANNER_RESPONSE" {
                let toolCalls: [Any]
                if let rawTools = row["tool_calls"], !(rawTools is NSNull) {
                    guard let parsedTools = rawTools as? [Any] else { break }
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
            parsed.append(.init(
                step: step,
                type: type,
                source: rowSource,
                isCompletePlannerReply: isCompletePlannerReply,
                content: row["content"] as? String
            ))
        }
        guard !parsed.isEmpty else { return nil }
        return parsed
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

    static func read(
        id: String,
        turn: String,
        path: String,
        allowActive: Bool = false,
        cache: AntigravityNativeReplyCache = .shared
    ) throws -> AntigravityNativeReplySnapshot? {
        guard UUID(uuidString: id) != nil else { return nil }
        let file = URL(fileURLWithPath: path).resolvingSymlinksInPath()
        let logs = file.deletingLastPathComponent(), system = logs.deletingLastPathComponent(), artifact = system.deletingLastPathComponent()
        guard
            ["transcript.jsonl", "transcript_full.jsonl"].contains(file.lastPathComponent), logs.lastPathComponent == "logs", system.lastPathComponent == ".system_generated", artifact.lastPathComponent == id,
            artifact.deletingLastPathComponent().lastPathComponent == "brain" else { return nil }
        let root = artifact.deletingLastPathComponent().deletingLastPathComponent()
        let database = root.appendingPathComponent("conversation_summaries.db")
        let nativeStepsDatabaseURL = root.appendingPathComponent("conversations").appendingPathComponent("\(id).db")

        guard let checkout = cache.checkoutSummaryHandle(path: database.path) else {
            return nil
        }
        let summaryHandle = checkout.handle
        let cacheGeneration = checkout.generation
        var summaryHealthy = true
        defer { cache.checkinSummaryHandle(summaryHandle, generation: cacheGeneration, healthy: summaryHealthy) }

        var nativeStepsHandle: AntigravityNativeReplyCache.NativeStepsHandle?
        var nativeStepsHealthy = true
        defer {
            if let nativeStepsHandle {
                cache.checkinNativeStepsHandle(nativeStepsHandle, healthy: nativeStepsHealthy)
            }
        }

        func summary() -> SummarySnapshot? {
            guard let statement = summaryHandle.preparedSummaryStatement() else {
                summaryHealthy = false
                return nil
            }
            sqlite3_reset(statement)
            sqlite3_clear_bindings(statement)
            defer {
                sqlite3_reset(statement)
                sqlite3_clear_bindings(statement)
            }
            return id.withCString { pointer in
                guard sqlite3_bind_text(statement, 1, pointer, -1, nil) == SQLITE_OK else {
                    summaryHealthy = false
                    return nil
                }
                let rc = sqlite3_step(statement)
                guard rc == SQLITE_ROW else {
                    if rc != SQLITE_DONE {
                        summaryHealthy = false
                    }
                    return nil
                }
                guard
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
        let beforeStamp = AntigravityNativeReplyCache.TranscriptStamp.read(path: file.path)
        let attributes = try FileManager.default.attributesOfItem(atPath: file.path)

        let parsedLines: [AntigravityNativeReplyCache.ParsedLine]
        if let beforeStamp, let cachedLines = cache.cachedTranscriptLines(path: file.path, stamp: beforeStamp) {
            parsedLines = cachedLines
        } else {
            cache.recordTranscriptRead()
            guard let freshlyParsed = try parseTranscriptTail(at: file) else {
                cache.invalidateTranscript(path: file.path)
                return nil
            }
            // Only cache a transcript whose file stamp remained stable across the read.
            if let beforeStamp, AntigravityNativeReplyCache.TranscriptStamp.read(path: file.path) == beforeStamp {
                cache.storeTranscriptLines(freshlyParsed, path: file.path, stamp: beforeStamp, generation: cacheGeneration)
            } else {
                cache.invalidateTranscript(path: file.path)
            }
            parsedLines = freshlyParsed
        }

        var found = false, answer: String?, tail = -1
        var expectedStep: Int?
        var atTurnEnd = true, isLatestTurn = true, currentTurnEndedWithError = false
        var latestReply: AgentNativeLatestReply?
        var supersededInTurn: Set<String> = []
        for entry in parsedLines {
            let step = entry.step
            let type = entry.type
            let rowSource = entry.source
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
                        handle: &nativeStepsHandle,
                        handleHealthy: &nativeStepsHealthy,
                        cache: cache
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
                        handle: &nativeStepsHandle,
                        handleHealthy: &nativeStepsHealthy,
                        cache: cache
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
                        handle: &nativeStepsHandle,
                        handleHealthy: &nativeStepsHealthy,
                        cache: cache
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
                if atTurnEnd {
                    atTurnEnd = false
                    if entry.isCompletePlannerReply {
                        answer = entry.content
                    } else if type == "ERROR" || type == "ERROR_MESSAGE" {
                        currentTurnEndedWithError = true
                    }
                } else if
                    entry.isCompletePlannerReply,
                    let content = entry.content?.trimmingCharacters(in: .whitespacesAndNewlines),
                    !content.isEmpty {
                    supersededInTurn.insert(content)
                }
            }
        }
        if !before.isIdle, isConversationKilled(summaryHandle: summaryHandle, summaryHealthy: &summaryHealthy, conversationID: id) {
            return nil
        }
        if before.isIdleWithPendingWork {
            guard
                hasConfirmedActiveWork(
                    summaryHandle: summaryHandle,
                    summaryHealthy: &summaryHealthy,
                    conversationID: id,
                    nativeStepsDatabaseURL: nativeStepsDatabaseURL,
                    nativeStepsHandle: &nativeStepsHandle,
                    nativeStepsHealthy: &nativeStepsHealthy,
                    cache: cache
                ) else {
                return nil
            }
        }
        if let expectedIdentity = nativeStepsHandle?.identity {
            guard AntigravityNativeReplyCache.FileIdentity.readOwnedRegularLstat(path: nativeStepsDatabaseURL.path) == expectedIdentity else {
                nativeStepsHealthy = false
                return nil
            }
        }
        guard AntigravityNativeReplyCache.FileIdentity.readStat(path: database.path) == summaryHandle.identity else {
            summaryHealthy = false
            return nil
        }
        guard
            found, tail + 1 == count, before == summary(),
            AntigravityNativeReplyCache.TranscriptStamp.read(path: file.path) == beforeStamp,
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
