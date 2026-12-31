import CtrlxServerWorkflowsTestSupport
@testable import CtrlxCore
import ConcurrencyExtras
import CSQLite
import CtrlxNetworking
import CtrlxPluginProtocol
import Dependencies
import Foundation
import Testing
@testable import AntigravityPluginCore
@testable import CtrlxServerCore
@testable import CtrlxServerWorkflows

@MainActor
struct AntigravityReplyRecoveryTests {
    @Test(arguments: [true, false])
    func unansweredWorkflowTurnCannotSucceedFromALaterReply(ordinary: Bool) async throws {
        let outcomes = LockIsolated<[AgentWorkflowTranscriptOutcome]>([])
        let instance = AgentWorkflowInstance(hostID: UUID(), pluginID: "antigravity", processID: 42, processRuntimeID: "fixture", workspacePane: .init(serverID: "fixture", sessionID: UUID(), windowID: UUID(), paneID: UUID()), paneID: "%1", conversationID: UUID().uuidString, displayName: "Fixture", workingDirectory: "/fixture", capabilities: .init(maximumInputBytes: 1_000), readiness: .ready)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-closed-turn-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("transcript.jsonl")
        try Data((#"{"step_index":0,"type":"USER_INPUT","source":"USER_EXPLICIT","content":"Task"}"# + "\n").utf8).write(to: file)
        let synchronize: (@Sendable (UUID) async throws -> Void)? = ordinary ? { @Sendable _ in } : nil
        let monitor = AgentReplyMonitor(state: { context in .init(isPending: true, instance: context.instance) }, completed: { _, _, outcome, _, _ in outcomes.withValue { $0.append(outcome) } }, waiting: { _, reason, _ in Issue.record(Comment(rawValue: reason)) }, inspect: { $0 }, synchronizeRecovery: synchronize, verifyFinalTranscript: !ordinary, onFailure: { Issue.record(Comment(rawValue: $0)) })
        try await withDependencies {
            $0[AntigravityNativeReplyClient.self] = .init(read: { _, _, _ in .init(answer: nil, idle: true, isLatestTurn: false) })
        } operation: {
            await monitor.verify(.init(id: UUID(), instance: instance, prompt: "Task", candidate: .init(kind: .submitted, nativeTurnID: "step-0", transcriptPath: file.path, text: "Task")), provider: AntigravityPluginCore(sidecar: EchoPluginCore()))
            try await wait { !outcomes.value.isEmpty }
            #expect(outcomes.value.count == 1)
            guard case .interrupted = outcomes.value.first else {
                Issue.record("An unanswered old turn must not provide a successful handoff")
                return
            }
        }
        await monitor.shutdown()
    }

    @Test(arguments: ["transcript.jsonl", "transcript_full.jsonl"], [false, true])
    func laterExplicitInputReleasesAnUnansweredLegacyWait(fileName: String, resumed: Bool) async throws {
        try await withDependencies {
            $0[AntigravityNativeReplyClient.self] = .liveValue
        } operation: {
            let f = try await AgentInteractionTestSupport()
            do {
                f.replyProvider = { _ in AntigravityPluginCore(sidecar: EchoPluginCore()) }
                _ = try f.create(UUID(), pluginID: "antigravity", title: "Chat", directory: f.root.path)
                let instance = try #require(try await f.catalog.snapshot(refresh: true).first)
                let path = f.root.appendingPathComponent("brain/\(instance.conversationID)/.system_generated/logs/\(fileName)")
                try FileManager.default.createDirectory(at: path.deletingLastPathComponent(), withIntermediateDirectories: true)
                var message = AgentMessage(instance: instance, text: "Original")
                message.status = .running
                message.issue = AgentWorkflowInspectionUnavailable().localizedDescription
                message.nativeEvent = .init(kind: .submitted, nativeTurnID: "step-0", transcriptPath: path.path, text: message.prompt)
                try await f.interaction.store.insert(message)
                let rows: [[String: Any]] = [
                    ["step_index": 0, "type": "USER_INPUT", "source": "USER_EXPLICIT", "content": message.prompt],
                    ["step_index": 1, "type": "PLANNER_RESPONSE", "status": "DONE", "content": "Working", "tool_calls": [["name": "run_command"]]],
                    ["step_index": 2, "type": "USER_INPUT", "source": "USER_EXPLICIT", "content": "Later input"],
                    ["step_index": 3, "type": "PLANNER_RESPONSE", "status": "DONE", "content": "Later reply", "tool_calls": []],
                ]
                try rows.reduce(into: Data()) { data, row in
                    try data.append(JSONSerialization.data(withJSONObject: row))
                    data.append(10)
                }.write(to: path)
                var db: OpaquePointer?
                try #require(sqlite3_open(f.root.appendingPathComponent("conversation_summaries.db").path, &db) == SQLITE_OK)
                defer { sqlite3_close(db) }
                try #require(sqlite3_exec(db, "CREATE TABLE conversation_summaries(conversation_id,status,not_fully_idle,step_count,last_modified_time); INSERT INTO conversation_summaries VALUES('\(instance.conversationID)','CASCADE_RUN_STATUS_IDLE',0,4,'r1');", nil, nil, nil) == SQLITE_OK)
                if resumed {
                    f.observations[0].processID += 1
                    f.observations[0].processRuntimeID = "resumed"
                }
                try await f.restartInteraction()
                try await wait { try await f.interaction.store.message(message.id)?.status == .failed }
                let settled = try #require(try await f.interaction.store.message(message.id))
                #expect(settled.answer == nil && settled.completedAt != nil)
                #expect(settled.issue?.contains("later input") == true)
                #expect(settled.instance == instance && settled.nativeEvent == message.nativeEvent)
                #expect(try await f.interaction.chatInputStatus(for: instance.agentID).pending == nil)
                #expect(try await f.interaction.availability(instance.agentID) == nil)
                #expect(f.writes.isEmpty)
            } catch {
                try await f.cleanup()
                throw error
            }
            try await f.cleanup()
        }
    }

    @Test(arguments: [true, false], ["transcript.jsonl", "transcript_full.jsonl"])
    func onlyOrdinaryMessagesRecoverSuccessWithoutStop(ordinary: Bool, fileName: String) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-native-recovery-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let id = UUID().uuidString.lowercased()
        let path = root.appendingPathComponent("brain/\(id)/.system_generated/logs/\(fileName)")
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

    @Test(arguments: ["transcript.jsonl", "transcript_full.jsonl"], [(false, 1), (false, 2), (true, 1), (true, 2)])
    func acceptedFollowUpWithANewTurnReleasesTheOriginalWait(fileName: String, scenario: (Bool, Int)) async throws {
        let (restart, followUps) = scenario
        try await withDependencies {
            $0[AntigravityNativeReplyClient.self] = .liveValue
        } operation: {
            let f = try await AgentInteractionTestSupport()
            do {
                f.replyProvider = { _ in AntigravityPluginCore(sidecar: EchoPluginCore()) }
                try await f.restartInteraction()
                _ = try f.create(UUID(), pluginID: "antigravity", title: "Chat", directory: f.root.path)
                let instance = try #require(try await f.catalog.snapshot(refresh: true).first)
                let path = f.root.appendingPathComponent("brain/\(instance.conversationID)/.system_generated/logs/\(fileName)")
                try FileManager.default.createDirectory(at: path.deletingLastPathComponent(), withIntermediateDirectories: true)
                let id = UUID()
                try await f.interaction.sendChat(id: id, instance: instance, text: "Original", followUp: false)
                let message = try #require(try await f.interaction.store.message(id))
                func record(_ row: [String: Any]) throws -> Data {
                    try JSONSerialization.data(withJSONObject: row) + Data([10])
                }
                var rows = try record(["step_index": 0, "type": "USER_INPUT", "source": "USER_EXPLICIT", "content": message.prompt])
                try rows.write(to: path)
                var db: OpaquePointer?
                try #require(sqlite3_open(f.root.appendingPathComponent("conversation_summaries.db").path, &db) == SQLITE_OK)
                defer { sqlite3_close(db) }
                try #require(sqlite3_exec(db, "CREATE TABLE conversation_summaries(conversation_id,status,not_fully_idle,step_count,last_modified_time); INSERT INTO conversation_summaries VALUES('\(instance.conversationID)','CASCADE_RUN_STATUS_RUNNING',1,1,'r1');", nil, nil, nil) == SQLITE_OK)
                let peer = try #require(PluginIngressPeer.capture(peerPID: instance.processID, userID: 501) { pid in
                    .init(processID: pid, parentProcessID: 1, userID: 501, startSeconds: 100, startMicroseconds: 0)
                })
                func event(_ kind: PluginWorkflowEvent.Kind, turn: Int, text: String) -> PluginEvent {
                    .init(pluginID: instance.pluginID, sessionID: instance.conversationID, tmuxPane: instance.paneID, workflow: .init(kind: kind, nativeTurnID: "step-\(turn)", transcriptPath: path.path, text: text))
                }
                try await f.interaction.receive(event(.submitted, turn: 0, text: message.prompt), peer: peer)
                try await wait { try await f.interaction.store.message(id)?.status == .running }
                f.observations[0].readiness = .busy
                try await wait { try await f.catalog.snapshot(refresh: true).first?.readiness == .busy }
                let busy = try #require(try await f.catalog.snapshot(refresh: true).first)
                #expect(busy.readiness == .busy)
                var receipts: [UUID] = []
                rows += try record(["step_index": 1, "type": "PLANNER_RESPONSE", "status": "DONE", "content": "Original reply", "tool_calls": []])
                for index in 1...followUps {
                    let receipt = UUID(), text = "Follow-up \(index)"
                    receipts.append(receipt)
                    try await f.interaction.sendChat(id: receipt, instance: busy, text: text, followUp: true)
                    rows += try record(["step_index": index * 2, "type": "USER_INPUT", "source": "USER_EXPLICIT", "content": text])
                    rows += try record(["step_index": index * 2 + 1, "type": "PLANNER_RESPONSE", "status": "DONE", "content": "Follow-up reply \(index)", "tool_calls": []])
                }
                try rows.write(to: path)
                try await f.interaction.receive(event(.stopCandidate, turn: followUps * 2, text: "Follow-up reply \(followUps)"), peer: peer)
                if restart {
                    try await f.restartInteraction()
                }
                try await Task.sleep(for: .milliseconds(100))
                #expect(try await f.interaction.store.message(id)?.status == .running)
                try #require(sqlite3_exec(db, "UPDATE conversation_summaries SET status='CASCADE_RUN_STATUS_IDLE',not_fully_idle=0,step_count=\((followUps + 1) * 2),last_modified_time='r2';", nil, nil, nil) == SQLITE_OK)
                f.observations[0].readiness = .ready
                try await wait { try await f.interaction.store.message(id)?.status == .succeeded }
                let settled = try #require(try await f.interaction.store.message(id))
                #expect(settled.answer == "Original reply" && settled.issue == nil)
                #expect(settled.nativeEvent?.kind == .submitted && settled.nativeEvent?.nativeTurnID == "step-0")
                #expect(try await f.interaction.chatInputStatus(for: instance.agentID).pending == nil)
                #expect(try await f.interaction.availability(instance.agentID) == nil)
                for receipt in receipts {
                    let accepted = try #require(try await f.interaction.store.message(receipt))
                    #expect(accepted.issue == nil)
                    #expect(accepted.status == .succeeded && accepted.answer == nil)
                }
                try await f.interaction.receive(event(.stopCandidate, turn: 0, text: "Original reply"), peer: peer)
                try await f.interaction.receive(event(.stopCandidate, turn: followUps * 2, text: "Follow-up reply \(followUps)"), peer: peer)
                #expect(try await f.interaction.store.message(id) == settled)
                #expect(f.writes == [message.prompt] + (1...followUps).map { "Follow-up \($0)" })
            } catch {
                try await f.cleanup()
                throw error
            }
            try await f.cleanup()
        }
    }

    private func wait(_ condition: () async throws -> Bool) async throws {
        for _ in 0..<200 {
            if try await condition() {
                return
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw AgentWorkflowError("The native reply did not settle")
    }
}
