import ConcurrencyExtras
import CSQLite
import CtrlxNetworking
import CtrlxPluginProtocol
import Dependencies
import Foundation
import Testing
@testable import AntigravityPluginCore
@testable import CtrlxServerFeature

@MainActor
struct AntigravityReplyRecoveryTests {
    @Test(arguments: [true, false])
    func onlyOrdinaryMessagesRecoverSuccessWithoutStop(ordinary: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-native-recovery-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let id = UUID().uuidString.lowercased()
        let path = root.appendingPathComponent("brain/\(id)/.system_generated/logs/transcript.jsonl")
        try FileManager.default.createDirectory(at: path.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data((#"{"step_index":0,"type":"USER_INPUT","source":"USER_EXPLICIT","content":"Task"}"# + "\n" + #"{"step_index":1,"type":"PLANNER_RESPONSE","status":"DONE","content":"Final","tool_calls":[]}"# + "\n").utf8).write(to: path)
        var db: OpaquePointer?
        try #require(sqlite3_open(root.appendingPathComponent("conversation_summaries.db").path, &db) == SQLITE_OK)
        defer { sqlite3_close(db) }
        try #require(sqlite3_exec(db, "CREATE TABLE conversation_summaries(conversation_id,status,not_fully_idle,step_count,last_modified_time);INSERT INTO conversation_summaries VALUES('\(id)','CASCADE_RUN_STATUS_IDLE',0,2,'r1')", nil, nil, nil) == SQLITE_OK)
        let outcomes = LockIsolated<[AgentWorkflowTranscriptOutcome]>([])
        let synchronize: (@Sendable (UUID) async throws -> Void)?
        if ordinary {
            synchronize = { _ in }
        } else {
            synchronize = nil
        }
        let monitor = AgentReplyMonitor(state: { context in .init(isPending: true, instance: context.instance) }, completed: { _, _, outcome, _, _ in outcomes.withValue { $0.append(outcome) } }, waiting: { _, reason, _ in Issue.record(Comment(rawValue: reason)) }, inspect: { $0 }, synchronizeRecovery: synchronize, onFailure: { Issue.record(Comment(rawValue: $0)) })
        let instance = AgentWorkflowInstance(hostID: UUID(), pluginID: "antigravity", processID: 42, processRuntimeID: "fixture", workspacePane: .init(serverID: "fixture", sessionID: UUID(), windowID: UUID(), paneID: UUID()), paneID: "%1", conversationID: id, displayName: "Fixture", workingDirectory: root.path, capabilities: .init(maximumInputBytes: 1_000), readiness: .ready)
        try await withDependencies {
            $0[AntigravityNativeReplyClient.self] = .liveValue
        } operation: {
            await monitor.verify(.init(id: UUID(), instance: instance, prompt: "Task", candidate: .init(kind: .submitted, nativeTurnID: "step-0", transcriptPath: path.path, text: "Task")), provider: AntigravityPluginCore(sidecar: EchoPluginCore()))
            for _ in 0..<50 {
                if !outcomes.value.isEmpty {
                    break
                }
                try await Task.sleep(for: .milliseconds(10))
            }
            #expect(outcomes.value == (ordinary ? [.succeeded("Final")] : []))
        }
        await monitor.shutdown()
    }
}
