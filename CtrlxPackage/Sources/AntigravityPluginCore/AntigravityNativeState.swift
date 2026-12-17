import CSQLite
import CtrlxNetworking
import CtrlxPluginProtocol
import Dependencies
import DependenciesMacros
import Foundation

@DependencyClient
struct AntigravityNativeStateClient: Sendable {
    var workingRevision: @Sendable (_ root: String, _ conversationID: String) async throws -> String?
    var idleRevision: @Sendable (_ root: String, _ conversationID: String) async throws -> String?
}

extension AntigravityNativeStateClient: DependencyKey {
    static let testValue = Self(workingRevision: { _, _ in nil }, idleRevision: { _, _ in nil })
    static let liveValue = Self(workingRevision: { root, id in
        guard UUID(uuidString: id) != nil else { return nil }
        let file = URL(fileURLWithPath: root).appendingPathComponent("antigravity-cli/conversation_summaries.db")
        var db: OpaquePointer?
        guard sqlite3_open_v2(file.path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_NOMUTEX, nil) == SQLITE_OK, let db else {
            if let db {
                sqlite3_close(db)
            }
            return nil
        }
        defer { sqlite3_close(db) }
        guard sqlite3_exec(db, "PRAGMA query_only=ON", nil, nil, nil) == SQLITE_OK else { return nil }
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT last_user_input_step_index,last_user_input_time FROM conversation_summaries WHERE conversation_id=? AND status='CASCADE_RUN_STATUS_RUNNING' AND last_user_input_step_index>=0", -1, &statement, nil) == SQLITE_OK, let statement else { return nil }
        return try id.withCString { pointer in
            defer { sqlite3_finalize(statement) }
            guard sqlite3_bind_text(statement, 1, pointer, -1, nil) == SQLITE_OK, sqlite3_step(statement) == SQLITE_ROW else { return nil }
            guard let time = sqlite3_column_text(statement, 1) else { return nil }
            let step = sqlite3_column_int64(statement, 0)
            let path = URL(fileURLWithPath: root).appendingPathComponent("antigravity-cli/brain/\(id)/.system_generated/logs/transcript.jsonl")
            guard try AntigravityNativeStateClient.hasExplicitInput(path, step: step) else { return nil }
            return "\(step):\(String(cString: time))"
        }
    }, idleRevision: { root, id in
        try settledIdleRevision(root: root, conversationID: id)
    })
}

extension AntigravityNativeStateClient {
    static func hasExplicitInput(_ path: URL, step: Int64) throws -> Bool {
        try explicitInputTail(path, step: step) != nil
    }

    private static func explicitInputTail(_ path: URL, step: Int64) throws -> Int64? {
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

    private static func settledIdleRevision(root: String, conversationID id: String) throws -> String? {
        guard UUID(uuidString: id) != nil else { return nil }
        let cli = URL(fileURLWithPath: root).appendingPathComponent("antigravity-cli")
        var db: OpaquePointer?
        guard sqlite3_open_v2(cli.appendingPathComponent("conversation_summaries.db").path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_NOMUTEX, nil) == SQLITE_OK, let db else {
            if let db {
                sqlite3_close(db)
            }
            return nil
        }
        defer { sqlite3_close(db) }
        guard sqlite3_exec(db, "PRAGMA query_only=ON", nil, nil, nil) == SQLITE_OK else { return nil }
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT last_user_input_step_index,step_count,last_modified_time FROM conversation_summaries WHERE conversation_id=? AND status='CASCADE_RUN_STATUS_IDLE' AND not_fully_idle=0 AND last_user_input_step_index>=0", -1, &statement, nil) == SQLITE_OK, let statement else { return nil }
        defer { sqlite3_finalize(statement) }
        return try id.withCString { pointer in
            guard
                sqlite3_bind_text(statement, 1, pointer, -1, nil) == SQLITE_OK, sqlite3_step(statement) == SQLITE_ROW,
                let modified = sqlite3_column_text(statement, 2) else { return nil }
            let step = sqlite3_column_int64(statement, 0), count = sqlite3_column_int64(statement, 1)
            let revision = String(cString: modified)
            let file = cli.appendingPathComponent("brain/\(id)/.system_generated/logs/transcript.jsonl")
            guard let tail = try explicitInputTail(file, step: step) else { return nil }
            if count != tail + 1 {
                // Native ERROR rows can be committed without appearing in JSONL.
                guard count == tail + 2, committedError(cli.appendingPathComponent("conversations/\(id).db"), step: count - 1) else { return nil }
            }
            return "\(step):\(count):\(revision)"
        }
    }

    private static func committedError(_ file: URL, step: Int64) -> Bool {
        var db: OpaquePointer?
        guard sqlite3_open_v2(file.path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_NOMUTEX, nil) == SQLITE_OK, let db else {
            if let db {
                sqlite3_close(db)
            }
            return false
        }
        defer { sqlite3_close(db) }
        guard sqlite3_exec(db, "PRAGMA query_only=ON", nil, nil, nil) == SQLITE_OK else { return false }
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT step_type,status FROM steps WHERE idx=?", -1, &statement, nil) == SQLITE_OK, let statement else { return false }
        defer { sqlite3_finalize(statement) }
        return sqlite3_bind_int64(statement, 1, step) == SQLITE_OK && sqlite3_step(statement) == SQLITE_ROW
            && sqlite3_column_int(statement, 0) == 17 && sqlite3_column_int(statement, 1) == 3
    }
}

extension AntigravityPluginCore {
    func startNativeStateObservation() {
        nativeStateTask?.cancel()
        guard let host else { return }
        nativeStateTask = Task { [weak self] in
            @Dependency(AntigravityNativeStateClient.self) var native
            let root = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".gemini").path
            var observed: [String: String] = [:]
            var verifiedResumes: [String: String] = [:]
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
                    let known = await self?.knowsDefaultConfiguration(origin.conversationID) == true
                    let process = origin.runtimeID + ":" + origin.conversationID
                    if !known, verifiedResumes[pane] != process {
                        guard
                            let invocation = await host.processInvocation(matching: origin),
                            Self.isDefaultResume(invocation, conversationID: origin.conversationID, root: root) else { continue }
                        verifiedResumes[pane] = process
                    }
                    let working = try? await native.workingRevision(root, origin.conversationID)
                    let isWorking = working != nil
                    let observedRevision: String?
                    if let working {
                        observedRevision = working
                    } else {
                        observedRevision = try? await native.idleRevision(root, origin.conversationID)
                    }
                    guard let revision = observedRevision else { continue }
                    let key = origin.runtimeID + ":" + origin.conversationID + ":\(isWorking):" + revision
                    guard
                        observed[pane] != key, await self?.hasNativeForm(pane) == false,
                        let lines = await host.terminalSnapshot(paneID: pane),
                        !lines.contains(where: { $0.contains("↑/↓ Navigate") || $0.contains("Requesting permission for:") }),
                        let latest = await host.eventOrigin(paneID: pane), latest.runtimeID == origin.runtimeID,
                        latest.conversationID == origin.conversationID else { continue }
                    let confirmed = isWorking
                        ? try? await native.workingRevision(root, origin.conversationID)
                        : try? await native.idleRevision(root, origin.conversationID)
                    guard confirmed == revision else { continue }
                    guard !Task.isCancelled else { return }
                    let sequence = UInt64(ProcessInfo.processInfo.systemUptime * 1_000_000)
                    var event = PluginEvent(pluginID: Self.pluginID, sessionID: origin.conversationID, state: isWorking ? .working : .idle, tmuxPane: pane, sourceSequence: sequence)
                    event.nativeStateRevision = Int(revision.prefix(while: { $0 != ":" }))
                    await host.emit(event, origin: origin)
                    observed[pane] = key
                }
                try? await Task.sleep(for: .milliseconds(500))
            }
        }
    }

    static func isDefaultResume(_ invocation: AgentResumeInvocation, conversationID: String, root: String) -> Bool {
        guard
            invocation.configurationRoots["ANTIGRAVITY_APP_DATA_DIR"] == nil,
            invocation.configurationRoots["ANTIGRAVITY_GEMINI_DIR"].map({ URL(fileURLWithPath: $0).standardizedFileURL == URL(fileURLWithPath: root).standardizedFileURL }) ?? true,
            (try? capture(invocation.arguments)) != nil else { return false }
        var arguments = invocation.arguments[...]
        var selected: String?
        let values: Set = ["--model", "--effort", "--mode", "--agent", "--add-dir", "--project", "--settings", "--prompt-interactive", "-i", "--print", "-p", "--prompt"]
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

    private func knowsDefaultConfiguration(_ id: String) -> Bool {
        knownDefaultConversations.contains(id)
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
