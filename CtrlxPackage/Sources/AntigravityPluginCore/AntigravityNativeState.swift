import CSQLite
import CtrlxNetworking
import CtrlxPluginProtocol
import Dependencies
import DependenciesMacros
import Foundation

@DependencyClient
struct AntigravityNativeStateClient: Sendable {
    var workingRevision: @Sendable (_ root: String, _ conversationID: String) async throws -> String?
}

extension AntigravityNativeStateClient: DependencyKey {
    static let testValue = Self(workingRevision: { _, _ in nil })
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
        return id.withCString { pointer in
            defer { sqlite3_finalize(statement) }
            guard sqlite3_bind_text(statement, 1, pointer, -1, nil) == SQLITE_OK, sqlite3_step(statement) == SQLITE_ROW else { return nil }
            guard let time = sqlite3_column_text(statement, 1) else { return nil }
            return "\(sqlite3_column_int64(statement, 0)):\(String(cString: time))"
        }
    })
}

extension AntigravityPluginCore {
    func startNativeStateObservation() {
        nativeStateTask?.cancel()
        guard let host else { return }
        nativeStateTask = Task { [weak self] in
            @Dependency(AntigravityNativeStateClient.self) var native
            let root = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".gemini").path
            var observed: [String: String] = [:]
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
                }
                for pane in panes {
                    guard
                        let origin = await host.eventOrigin(paneID: pane), await self?.knowsDefaultConfiguration(origin.conversationID) == true,
                        let revision = try? await native.workingRevision(root, origin.conversationID) else { continue }
                    let key = origin.runtimeID + ":" + origin.conversationID + ":" + revision
                    guard
                        observed[pane] != key, await self?.hasNativeForm(pane) == false,
                        let lines = await host.terminalSnapshot(paneID: pane),
                        !lines.contains(where: { $0.contains("↑/↓ Navigate") || $0.contains("Requesting permission for:") }),
                        let latest = await host.eventOrigin(paneID: pane), latest.runtimeID == origin.runtimeID,
                        latest.conversationID == origin.conversationID,
                        (try? await native.workingRevision(root, origin.conversationID)) == revision else { continue }
                    guard !Task.isCancelled else { return }
                    let sequence = UInt64(ProcessInfo.processInfo.systemUptime * 1_000_000)
                    var event = PluginEvent(pluginID: Self.pluginID, sessionID: origin.conversationID, state: .working, tmuxPane: pane, sourceSequence: sequence)
                    event.nativeStateRevision = Int(revision.prefix(while: { $0 != ":" }))
                    await host.emit(event, origin: origin)
                    observed[pane] = key
                }
                try? await Task.sleep(for: .milliseconds(500))
            }
        }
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
