import CSQLite
import CtrlxNetworking
import CtrlxPluginProtocol
import Darwin
import Dependencies
import DependenciesMacros
import Foundation

@DependencyClient
struct AntigravityNativeStateClient: Sendable {
    var workingRevision: @Sendable (_ root: String, _ conversationID: String) async throws -> String?
    var idleRevision: @Sendable (_ root: String, _ conversationID: String) async throws -> String?
    var title: @Sendable (_ root: String, _ conversationID: String) async throws -> String?
}

extension AntigravityNativeStateClient: DependencyKey {
    static let testValue = Self(workingRevision: { _, _ in nil }, idleRevision: { _, _ in nil }, title: { _, _ in nil })
    static let liveValue: Self = liveCached()

    static func liveCached(cache: AntigravityNativeStateCache = .init()) -> Self {
        Self(
            workingRevision: { root, id in
                try await cache.workingRevision(root: root, conversationID: id)
            },
            idleRevision: { root, id in
                try await cache.idleRevision(root: root, conversationID: id)
            },
            title: { root, id in
                await cache.title(root: root, conversationID: id)
            }
        )
    }
}

/// Version-gated SQLite and stat-gated transcript cache for Antigravity native state polling.
///
/// The observation loop polls every 500 ms per active `agy` pane. A persistent
/// read-only SQLite handle checks `PRAGMA data_version` before querying so
/// concurrent WAL commits can never be masked by a stale file `stat`, while
/// unchanged databases and transcripts skip repeated schema parsing, table
/// scans, and 2 MiB JSONL reads.
actor AntigravityNativeStateCache {
    struct Metrics: Equatable, Sendable {
        var databaseOpens = 0
        var summaryQueries = 0
        var transcriptReads = 0
        var committedErrorChecks = 0
    }

    private struct FileStamp: Equatable {
        let device: dev_t
        let inode: ino_t
        let size: off_t
        let modifiedSeconds: Int
        let modifiedNanoseconds: Int

        static func read(path: String) -> Self? {
            var info = stat()
            guard stat(path, &info) == 0 else { return nil }
            return Self(
                device: info.st_dev,
                inode: info.st_ino,
                size: info.st_size,
                modifiedSeconds: info.st_mtimespec.tv_sec,
                modifiedNanoseconds: info.st_mtimespec.tv_nsec
            )
        }
    }

    private struct WorkingRow: Equatable {
        let step: Int64
        let time: String
    }

    private struct IdleRow: Equatable {
        let step: Int64
        let count: Int64
        let modified: String
    }

    private enum QueryOutcome<Row> {
        case row(Row)
        case missing
        case schemaUnavailable
        case transientError
    }

    private struct SummaryKey: Hashable {
        let root: String
        let conversationID: String
    }

    private struct VersionedRow<Row> {
        let handleToken: UUID
        let dataVersion: Int64
        let row: Row?
    }

    private struct TranscriptCacheEntry {
        let stamp: FileStamp
        let step: Int64
        let tail: Int64?
    }

    final private class SummaryDatabaseHandle {
        let token = UUID()
        let device: dev_t
        let inode: ino_t
        private var db: OpaquePointer?
        private var dataVersionStatement: OpaquePointer?
        private var workingStatement: OpaquePointer?
        private var idleStatement: OpaquePointer?
        private var titleStatement: OpaquePointer?

        init?(path: String, device: dev_t, inode: ino_t) {
            var connection: OpaquePointer?
            guard sqlite3_open_v2(path, &connection, SQLITE_OPEN_READWRITE | SQLITE_OPEN_NOMUTEX, nil) == SQLITE_OK, let connection else {
                if let connection {
                    sqlite3_close(connection)
                }
                return nil
            }
            sqlite3_busy_timeout(connection, 50)
            guard sqlite3_exec(connection, "PRAGMA query_only=ON", nil, nil, nil) == SQLITE_OK else {
                sqlite3_close(connection)
                return nil
            }
            var versionStmt: OpaquePointer?
            guard sqlite3_prepare_v2(connection, "PRAGMA data_version", -1, &versionStmt, nil) == SQLITE_OK, let versionStmt else {
                sqlite3_close(connection)
                return nil
            }
            self.device = device
            self.inode = inode
            self.db = connection
            self.dataVersionStatement = versionStmt
        }

        deinit {
            if let titleStatement {
                sqlite3_finalize(titleStatement)
            }
            if let workingStatement {
                sqlite3_finalize(workingStatement)
            }
            if let idleStatement {
                sqlite3_finalize(idleStatement)
            }
            if let dataVersionStatement {
                sqlite3_finalize(dataVersionStatement)
            }
            if let db {
                sqlite3_close(db)
            }
        }

        func dataVersion() -> Int64? {
            guard let statement = dataVersionStatement else { return nil }
            sqlite3_reset(statement)
            defer { sqlite3_reset(statement) }
            guard sqlite3_step(statement) == SQLITE_ROW else { return nil }
            return sqlite3_column_int64(statement, 0)
        }

        func queryWorking(conversationID id: String) -> QueryOutcome<WorkingRow> {
            guard let statement = preparedWorkingStatement() else {
                return .schemaUnavailable
            }
            sqlite3_reset(statement)
            sqlite3_clear_bindings(statement)
            defer {
                sqlite3_reset(statement)
                sqlite3_clear_bindings(statement)
            }
            return id.withCString { pointer in
                guard sqlite3_bind_text(statement, 1, pointer, -1, nil) == SQLITE_OK else {
                    return .transientError
                }
                let rc = sqlite3_step(statement)
                if rc == SQLITE_ROW {
                    guard let timePtr = sqlite3_column_text(statement, 1) else {
                        return .missing
                    }
                    return .row(WorkingRow(
                        step: sqlite3_column_int64(statement, 0),
                        time: String(cString: timePtr)
                    ))
                }
                return rc == SQLITE_DONE ? .missing : .transientError
            }
        }

        func queryIdle(conversationID id: String) -> QueryOutcome<IdleRow> {
            guard let statement = preparedIdleStatement() else {
                return .schemaUnavailable
            }
            sqlite3_reset(statement)
            sqlite3_clear_bindings(statement)
            defer {
                sqlite3_reset(statement)
                sqlite3_clear_bindings(statement)
            }
            return id.withCString { pointer in
                guard sqlite3_bind_text(statement, 1, pointer, -1, nil) == SQLITE_OK else {
                    return .transientError
                }
                let rc = sqlite3_step(statement)
                if rc == SQLITE_ROW {
                    guard let modifiedPtr = sqlite3_column_text(statement, 2) else {
                        return .missing
                    }
                    return .row(IdleRow(
                        step: sqlite3_column_int64(statement, 0),
                        count: sqlite3_column_int64(statement, 1),
                        modified: String(cString: modifiedPtr)
                    ))
                }
                return rc == SQLITE_DONE ? .missing : .transientError
            }
        }

        func queryTitle(conversationID id: String) -> QueryOutcome<String> {
            guard let statement = preparedTitleStatement() else {
                return .schemaUnavailable
            }
            sqlite3_reset(statement)
            sqlite3_clear_bindings(statement)
            defer {
                sqlite3_reset(statement)
                sqlite3_clear_bindings(statement)
            }
            return id.withCString { pointer in
                guard sqlite3_bind_text(statement, 1, pointer, -1, nil) == SQLITE_OK else {
                    return .transientError
                }
                let rc = sqlite3_step(statement)
                if rc == SQLITE_ROW {
                    guard let titlePtr = sqlite3_column_text(statement, 0) else {
                        return .missing
                    }
                    let title = String(cString: titlePtr).trimmingCharacters(in: .whitespacesAndNewlines)
                    return title.isEmpty ? .missing : .row(title)
                }
                return rc == SQLITE_DONE ? .missing : .transientError
            }
        }

        private func preparedWorkingStatement() -> OpaquePointer? {
            if let workingStatement {
                return workingStatement
            }
            guard let db else { return nil }
            var statement: OpaquePointer?
            let sql = "SELECT last_user_input_step_index,last_user_input_time FROM conversation_summaries WHERE conversation_id=? AND status='CASCADE_RUN_STATUS_RUNNING' AND last_user_input_step_index>=0"
            guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
                return nil
            }
            workingStatement = statement
            return statement
        }

        private func preparedIdleStatement() -> OpaquePointer? {
            if let idleStatement {
                return idleStatement
            }
            guard let db else { return nil }
            var statement: OpaquePointer?
            let sql = "SELECT last_user_input_step_index,step_count,last_modified_time FROM conversation_summaries WHERE conversation_id=? AND status='CASCADE_RUN_STATUS_IDLE' AND not_fully_idle=0 AND last_user_input_step_index>=0"
            guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
                return nil
            }
            idleStatement = statement
            return statement
        }

        private func preparedTitleStatement() -> OpaquePointer? {
            if let titleStatement {
                return titleStatement
            }
            guard let db else { return nil }
            var statement: OpaquePointer?
            let sql = "SELECT title FROM conversation_summaries WHERE conversation_id=? AND non_top_level=0"
            guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
                return nil
            }
            titleStatement = statement
            return statement
        }
    }

    private static let maxCachedEntries = 128

    private var handles: [String: SummaryDatabaseHandle] = [:]
    private var workingCache: [SummaryKey: VersionedRow<WorkingRow>] = [:]
    private var idleCache: [SummaryKey: VersionedRow<IdleRow>] = [:]
    private var titleCache: [SummaryKey: VersionedRow<String>] = [:]
    private var transcriptCache: [String: TranscriptCacheEntry] = [:]
    private var metricsValue = Metrics()

    func metrics() -> Metrics {
        metricsValue
    }

    func workingRevision(root: String, conversationID id: String) throws -> String? {
        guard UUID(uuidString: id) != nil else { return nil }
        guard let row = workingRow(root: root, conversationID: id) else { return nil }
        let path = URL(fileURLWithPath: root).appendingPathComponent("antigravity-cli/brain/\(id)/.system_generated/logs/transcript.jsonl")
        guard try explicitInputTail(path: path, step: row.step) != nil else { return nil }
        return "\(row.step):\(row.time)"
    }

    func idleRevision(root: String, conversationID id: String) throws -> String? {
        guard UUID(uuidString: id) != nil else { return nil }
        guard let row = idleRow(root: root, conversationID: id) else { return nil }
        let cli = URL(fileURLWithPath: root).appendingPathComponent("antigravity-cli")
        let file = cli.appendingPathComponent("brain/\(id)/.system_generated/logs/transcript.jsonl")
        guard let tail = try explicitInputTail(path: file, step: row.step) else { return nil }
        if row.count != tail + 1 {
            // Native ERROR rows can be committed without appearing in JSONL.
            guard
                row.count == tail + 2,
                committedError(file: cli.appendingPathComponent("conversations/\(id).db"), step: row.count - 1)
            else { return nil }
        }
        return "\(row.step):\(row.count):\(row.modified)"
    }

    private func summaryHandle(root: String) -> (handle: SummaryDatabaseHandle, dataVersion: Int64)? {
        let dbPath = URL(fileURLWithPath: root).appendingPathComponent("antigravity-cli/conversation_summaries.db").path
        guard let databaseStamp = FileStamp.read(path: dbPath) else {
            invalidateRoot(root)
            return nil
        }

        let handle: SummaryDatabaseHandle
        if let existing = handles[root], existing.device == databaseStamp.device, existing.inode == databaseStamp.inode {
            handle = existing
        } else {
            invalidateRoot(root)
            metricsValue.databaseOpens += 1
            guard let opened = SummaryDatabaseHandle(path: dbPath, device: databaseStamp.device, inode: databaseStamp.inode) else {
                return nil
            }
            handles[root] = opened
            handle = opened
        }

        // Read `PRAGMA data_version` before executing SELECT. Caching the query
        // result under this pre-read version guarantees that any concurrent WAL
        // commit advances the next poll's version and self-heals immediately.
        guard let version = handle.dataVersion() else {
            invalidateRoot(root)
            return nil
        }
        return (handle, version)
    }

    func title(root: String, conversationID id: String) -> String? {
        guard UUID(uuidString: id) != nil else { return nil }
        guard let (handle, version) = summaryHandle(root: root) else { return nil }
        let key = SummaryKey(root: root, conversationID: id)
        if let cached = titleCache[key], cached.handleToken == handle.token, cached.dataVersion == version {
            return cached.row
        }
        metricsValue.summaryQueries += 1
        switch handle.queryTitle(conversationID: id) {
        case let .row(title):
            if titleCache.count >= Self.maxCachedEntries {
                titleCache.removeAll(keepingCapacity: true)
            }
            titleCache[key] = VersionedRow(handleToken: handle.token, dataVersion: version, row: title)
            return title
        case .missing:
            if titleCache.count >= Self.maxCachedEntries {
                titleCache.removeAll(keepingCapacity: true)
            }
            titleCache[key] = VersionedRow(handleToken: handle.token, dataVersion: version, row: nil)
            return nil
        case .schemaUnavailable:
            return nil
        case .transientError:
            invalidateRoot(root)
            return nil
        }
    }

    private func invalidateRoot(_ root: String) {
        handles.removeValue(forKey: root)
        workingCache = workingCache.filter { $0.key.root != root }
        idleCache = idleCache.filter { $0.key.root != root }
        titleCache = titleCache.filter { $0.key.root != root }
    }

    private func workingRow(root: String, conversationID id: String) -> WorkingRow? {
        guard let (handle, version) = summaryHandle(root: root) else { return nil }
        let key = SummaryKey(root: root, conversationID: id)
        if let cached = workingCache[key], cached.handleToken == handle.token, cached.dataVersion == version {
            return cached.row
        }
        metricsValue.summaryQueries += 1
        switch handle.queryWorking(conversationID: id) {
        case let .row(row):
            if workingCache.count >= Self.maxCachedEntries {
                workingCache.removeAll(keepingCapacity: true)
            }
            workingCache[key] = VersionedRow(handleToken: handle.token, dataVersion: version, row: row)
            return row
        case .missing:
            if workingCache.count >= Self.maxCachedEntries {
                workingCache.removeAll(keepingCapacity: true)
            }
            workingCache[key] = VersionedRow(handleToken: handle.token, dataVersion: version, row: nil)
            return nil
        case .schemaUnavailable:
            return nil
        case .transientError:
            invalidateRoot(root)
            return nil
        }
    }

    private func idleRow(root: String, conversationID id: String) -> IdleRow? {
        guard let (handle, version) = summaryHandle(root: root) else { return nil }
        let key = SummaryKey(root: root, conversationID: id)
        if let cached = idleCache[key], cached.handleToken == handle.token, cached.dataVersion == version {
            return cached.row
        }
        metricsValue.summaryQueries += 1
        switch handle.queryIdle(conversationID: id) {
        case let .row(row):
            if idleCache.count >= Self.maxCachedEntries {
                idleCache.removeAll(keepingCapacity: true)
            }
            idleCache[key] = VersionedRow(handleToken: handle.token, dataVersion: version, row: row)
            return row
        case .missing:
            if idleCache.count >= Self.maxCachedEntries {
                idleCache.removeAll(keepingCapacity: true)
            }
            idleCache[key] = VersionedRow(handleToken: handle.token, dataVersion: version, row: nil)
            return nil
        case .schemaUnavailable:
            return nil
        case .transientError:
            invalidateRoot(root)
            return nil
        }
    }

    private func explicitInputTail(path: URL, step: Int64) throws -> Int64? {
        let key = path.path
        guard let stamp = FileStamp.read(path: key) else {
            transcriptCache.removeValue(forKey: key)
            throw CocoaError(.fileReadNoSuchFile)
        }
        if let cached = transcriptCache[key], cached.stamp == stamp, cached.step == step {
            return cached.tail
        }
        metricsValue.transcriptReads += 1
        let tail = try AntigravityNativeStateClient.explicitInputTail(path, step: step)
        if transcriptCache.count >= Self.maxCachedEntries {
            transcriptCache.removeAll(keepingCapacity: true)
        }
        transcriptCache[key] = TranscriptCacheEntry(stamp: stamp, step: step, tail: tail)
        return tail
    }

    private func committedError(file: URL, step: Int64) -> Bool {
        // Always re-verify the per-conversation DB on the rare missing-tail path
        // so in-place rewinds that reuse a step index cannot report stale Idle.
        guard FileStamp.read(path: file.path) != nil else {
            return false
        }
        metricsValue.committedErrorChecks += 1
        return AntigravityNativeStateClient.committedError(file, step: step) == true
    }
}

extension AntigravityNativeStateClient {
    static func hasExplicitInput(_ path: URL, step: Int64) throws -> Bool {
        try explicitInputTail(path, step: step) != nil
    }

    fileprivate static func explicitInputTail(_ path: URL, step: Int64) throws -> Int64? {
        let source = try FileHandle(forReadingFrom: path)
        defer { try? source.close() }
        let end = try source.seekToEnd()
        let limit: UInt64 = 2_097_152
        try source.seek(toOffset: end > limit ? end - limit : 0)
        let data = try source.read(upToCount: Int(limit)) ?? Data()
        guard data.last == 10 else { return nil }
        var tail: Int64?
        for line in data.split(separator: 10).reversed() {
            guard let row = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any] else { continue }
            if tail == nil {
                tail = row["step_index"] as? Int64
            }
            guard row["type"] as? String == "USER_INPUT", row["source"] as? String != "SYSTEM_SDK" else { continue }
            return row["source"] as? String == "USER_EXPLICIT" && (row["step_index"] as? Int64) == step ? tail : nil
        }
        return nil
    }

    fileprivate static func committedError(_ file: URL, step: Int64) -> Bool? {
        var db: OpaquePointer?
        guard sqlite3_open_v2(file.path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_NOMUTEX, nil) == SQLITE_OK, let db else {
            if let db {
                sqlite3_close(db)
            }
            return nil
        }
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, 50)
        guard sqlite3_exec(db, "PRAGMA query_only=ON", nil, nil, nil) == SQLITE_OK else { return nil }
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT step_type,status FROM steps WHERE idx=?", -1, &statement, nil) == SQLITE_OK, let statement else { return nil }
        defer { sqlite3_finalize(statement) }
        guard sqlite3_bind_int64(statement, 1, step) == SQLITE_OK else { return nil }
        let rc = sqlite3_step(statement)
        if rc == SQLITE_ROW {
            return sqlite3_column_int(statement, 0) == 17 && sqlite3_column_int(statement, 1) == 3
        }
        return rc == SQLITE_DONE ? false : nil
    }
}

extension AntigravityPluginCore {
    func startNativeStateObservation() {
        nativeStateTask?.cancel()
        guard let host else { return }
        nativeStateTask = Task { [weak self] in
            @Dependency(AntigravityNativeStateClient.self) var native
            let defaultRoot = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".gemini").standardizedFileURL.path
            var observed: [String: String] = [:]
            var verifiedResumes: [String: (process: String, root: String)] = [:]
            var panes: [String] = []
            var nextProcessScan = ContinuousClock.now
            while !Task.isCancelled {
                guard self != nil else { return }
                let needsRefresh = await self?.takeNativePaneRefresh() == true
                if needsRefresh || ContinuousClock.now >= nextProcessScan {
                    if let current = await host.agentPanesIfAvailable() {
                        panes = current
                    }
                    nextProcessScan = ContinuousClock.now.advanced(by: .seconds(5))
                    observed = observed.filter { panes.contains($0.key) }
                    verifiedResumes = verifiedResumes.filter { panes.contains($0.key) }
                }
                for pane in panes {
                    if await self?.hasNativeForm(pane) == true {
                        observed.removeValue(forKey: pane)
                        continue
                    }
                    guard let origin = await host.eventOrigin(paneID: pane) else { continue }
                    let process = origin.runtimeID + ":" + origin.conversationID
                    let resolvedRoot: String
                    if let knownRoot = await self?.knownConversationRoot(origin.conversationID) {
                        resolvedRoot = knownRoot
                    } else if let cached = verifiedResumes[pane], cached.process == process {
                        resolvedRoot = cached.root
                    } else {
                        guard
                            let invocation = await host.processInvocation(matching: origin),
                            let allowedRoots = await self?.allConfigRoots(),
                            let candidateRoot = Self.verifiedResumeRoot(
                                invocation,
                                conversationID: origin.conversationID,
                                defaultRoot: defaultRoot,
                                allowedRoots: Set(allowedRoots)
                            ) else { continue }
                        verifiedResumes[pane] = (process, candidateRoot)
                        resolvedRoot = candidateRoot
                    }
                    let working = try? await native.workingRevision(resolvedRoot, origin.conversationID)
                    let isWorking = working != nil
                    let observedRevision: String?
                    if let working {
                        observedRevision = working
                    } else {
                        observedRevision = try? await native.idleRevision(resolvedRoot, origin.conversationID)
                    }
                    guard let revision = observedRevision else { continue }
                    let key = origin.runtimeID + ":" + resolvedRoot + ":" + origin.conversationID + ":\(isWorking):" + revision
                    guard
                        observed[pane] != key, await self?.hasNativeForm(pane) == false,
                        let lines = await host.terminalSnapshot(paneID: pane),
                        !lines.contains(where: { $0.contains("↑/↓ Navigate") || $0.contains("Requesting permission for:") }),
                        let latest = await host.eventOrigin(paneID: pane), latest.runtimeID == origin.runtimeID,
                        latest.conversationID == origin.conversationID else { continue }
                    let confirmed = isWorking
                        ? try? await native.workingRevision(resolvedRoot, origin.conversationID)
                        : try? await native.idleRevision(resolvedRoot, origin.conversationID)
                    guard confirmed == revision else { continue }
                    guard !Task.isCancelled else { return }
                    guard let sequence = await self?.nextObservedSequence() else { return }
                    var event = PluginEvent(pluginID: Self.pluginID, sessionID: origin.conversationID, state: isWorking ? .working : .idle, tmuxPane: pane, sourceSequence: sequence)
                    event.nativeStateRevision = Int(revision.prefix(while: { $0 != ":" }))
                    await host.emit(event, origin: origin)
                    observed[pane] = key
                }
                try? await Task.sleep(for: .milliseconds(500))
            }
        }
    }

    static func verifiedResumeRoot(
        _ invocation: AgentResumeInvocation,
        conversationID: String,
        defaultRoot: String,
        allowedRoots: Set<String>
    ) -> String? {
        guard invocation.configurationRoots["ANTIGRAVITY_APP_DATA_DIR"] == nil else { return nil }
        let candidate = invocation.configurationRoots["ANTIGRAVITY_GEMINI_DIR"].map {
            URL(fileURLWithPath: $0).standardizedFileURL.path
        } ?? defaultRoot
        guard allowedRoots.contains(candidate) else { return nil }
        guard isDefaultResume(invocation, conversationID: conversationID, root: candidate) else { return nil }
        return candidate
    }

    static func isDefaultResume(_ invocation: AgentResumeInvocation, conversationID: String, root: String) -> Bool {
        guard
            invocation.configurationRoots["ANTIGRAVITY_APP_DATA_DIR"] == nil,
            invocation.configurationRoots["ANTIGRAVITY_GEMINI_DIR"].map({ URL(fileURLWithPath: $0).standardizedFileURL == URL(fileURLWithPath: root).standardizedFileURL }) ?? true,
            (try? capture(invocation.arguments)) != nil else { return false }
        var arguments = invocation.arguments[...]
        var selected: String?
        let values: Set = ["--model", "--effort", "--mode", "--agent", "--add-dir", "--project", "--settings", "--prompt-interactive", "-i", "--print", "-p", "--prompt", "--gemini_dir"]
        while let argument = arguments.popFirst() {
            if argument == "--" {
                break
            }
            let parts = argument.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
            if ["--conversation", "--resume", "-r"].contains(parts[0]) {
                guard selected == nil else { return false }
                selected = parts.count == 2 ? parts[1] : arguments.popFirst()
            } else if values.contains(parts[0]), parts.count == 1 {
                _ = arguments.popFirst()
            }
        }
        return selected == conversationID
    }

    private func knownConversationRoot(_ id: String) -> String? {
        knownConversationRoots[id]
    }

    private func takeNativePaneRefresh() -> Bool {
        let value = nativeStateNeedsPaneRefresh
        nativeStateNeedsPaneRefresh = false
        return value
    }

    private func hasNativeForm(_ pane: String) -> Bool {
        nativeForms[pane] != nil
    }
}
