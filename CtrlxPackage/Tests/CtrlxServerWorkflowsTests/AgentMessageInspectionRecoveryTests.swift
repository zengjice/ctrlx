import CtrlxServerWorkflowsTestSupport
@testable import CtrlxCore
import CodexPluginCore
import ConcurrencyExtras
import CtrlxNetworking
import CtrlxPluginProtocol
import Foundation
import Testing
@testable import CtrlxServerCore
@testable import CtrlxServerWorkflows

@MainActor
struct AgentMessageInspectionRecoveryTests {
    @Test(arguments: ["partial", "missing-turn"])
    func incompleteTranscriptKeepsTheWarningUntilTheTurnIsCaughtUp(scenario: String) async throws {
        let legacy = AgentWorkflowInspectionUnavailable().localizedDescription
        let f = try await fixture(finished: false, issue: legacy)
        do {
            let path = try URL(fileURLWithPath: #require(f.message.nativeEvent).transcriptPath)
            let data: Data
            if scenario == "partial" {
                data = try Data(contentsOf: path) + Data(#"{"type":"event_msg""#.utf8)
            } else {
                data = try JSONSerialization.data(withJSONObject: ["type": "session_meta", "payload": ["id": f.instance.conversationID]]) + Data([10])
            }
            try data.write(to: path)
            let inspections = LockIsolated(0)
            f.support.inspectReply = { instance in
                inspections.withValue { $0 += 1 }
                return instance
            }
            try await f.support.restartInteraction(verificationTimeout: .seconds(10))
            try await wait { inspections.value >= 1 }
            try await Task.sleep(for: .milliseconds(250))
            #expect(try await f.support.interaction.store.message(f.message.id)?.issue == legacy)
            await #expect(throws: AgentWorkflowError.self) {
                try await f.support.interaction.sendChat(id: UUID(), instance: f.instance, text: "Follow up", followUp: true)
            }
            let suffix = if scenario == "partial" {
                Data(",\"payload\":{\"type\":\"token_count\"}}\n".utf8)
            } else {
                try JSONSerialization.data(withJSONObject: ["type": "event_msg", "payload": ["type": "task_started", "turn_id": "turn"]]) + Data([10])
            }
            let file = try FileHandle(forWritingTo: path)
            try file.seekToEnd()
            try file.write(contentsOf: suffix)
            try file.close()
            try await wait { try await f.support.interaction.store.message(f.message.id)?.issue == nil }
            #expect(try await f.support.interaction.chatInputStatus(for: f.instance.agentID, following: f.instance).pending == nil)
            try await f.support.interaction.sendChat(id: UUID(), instance: f.instance, text: "Follow up", followUp: true)
            #expect(f.support.nativeWrites == ["Follow up"] && f.support.writes.isEmpty)
        } catch {
            try await f.support.cleanup()
            throw error
        }
        try await f.support.cleanup()
    }

    @Test(arguments: ["ingress", "final-inspection"], [false, true])
    func incompleteVerificationKeepsFollowUpsBlocked(stage: String, restart: Bool) async throws {
        let f = try await fixture(finished: true)
        do {
            let unavailable = LockIsolated(true), inspections = LockIsolated(0), syncs = LockIsolated(0)
            f.support.inspectReply = { instance in
                let count = inspections.withValue { $0 += 1
                    return $0
                }
                if stage == "final-inspection", unavailable.value, count.isMultiple(of: 2) {
                    throw AgentWorkflowInspectionUnavailable()
                }
                return instance
            }
            f.support.synchronizeEvents = {
                syncs.withValue { $0 += 1 }
                if stage == "ingress", unavailable.value {
                    throw AgentWorkflowInspectionUnavailable()
                }
            }
            try await f.support.restartInteraction(verificationTimeout: .seconds(10))
            try await wait { try await f.support.interaction.store.message(f.message.id)?.issue != nil }
            if restart {
                await f.support.interaction.shutdown()
                try await f.support.interaction.store.update(f.message.id) { $0.issue = AgentWorkflowInspectionUnavailable().localizedDescription }
                inspections.setValue(0)
                syncs.setValue(0)
                try await f.support.restartInteraction(verificationTimeout: .seconds(10))
            }
            try await wait { syncs.value >= 3 }
            let saved = try #require(try await f.support.interaction.store.message(f.message.id))
            #expect(saved.status == .running && saved.issue != nil)
            #expect(try await f.support.interaction.chatInputStatus(for: f.instance.agentID, following: f.instance).pending != nil)
            await #expect(throws: AgentWorkflowError.self) {
                try await f.support.interaction.sendChat(id: UUID(), instance: f.instance, text: "Follow up", followUp: true)
            }
            #expect(f.support.nativeWrites.isEmpty && f.support.writes.isEmpty)
            unavailable.setValue(false)
            try await wait { try await f.support.interaction.store.message(f.message.id)?.status == .succeeded }
            let completed = try #require(try await f.support.interaction.store.message(f.message.id))
            #expect(completed.answer == "Final reply" && completed.issue == nil)
            #expect(try await f.support.interaction.chatInputStatus(for: f.instance.agentID, following: f.instance).pending == nil)
            #expect(f.support.nativeWrites.isEmpty && f.support.writes.isEmpty)
        } catch {
            try await f.support.cleanup()
            throw error
        }
        try await f.support.cleanup()
    }

    @Test(arguments: ["uncertain", "interrupted-submission", "other-error", "clean", "temporary", "legacy"], [false, true])
    func temporaryFailurePreservesExistingErrorsThroughService(scenario: String, resumed: Bool) async throws {
        let protected = ["uncertain", "interrupted-submission", "other-error"].contains(scenario)
        let originalIssue: String? = switch scenario {
        case "uncertain",
             "other-error": "The submitted write could not be confirmed."
        case "temporary": AgentWorkflowInspectionUnavailable.messageWaitReason
        case "legacy": AgentWorkflowInspectionUnavailable().localizedDescription
        default: nil
        }
        let status: AgentWorkflowInvocationStatus = switch scenario {
        case "uncertain": .uncertain
        case "interrupted-submission": .awaitingAcceptance
        default: .running
        }
        let f = try await fixture(finished: false, status: status, issue: originalIssue)
        do {
            if resumed {
                f.support.observations[0].processID += 1
                f.support.observations[0].processRuntimeID = "resumed"
            }
            let unavailable = LockIsolated(true), inspections = LockIsolated(0)
            f.support.inspectReply = { instance in
                inspections.withValue { $0 += 1 }
                if unavailable.value {
                    throw AgentWorkflowInspectionUnavailable()
                }
                return instance
            }
            try await f.support.restartInteraction(verificationTimeout: .seconds(10))
            try await wait { inspections.value >= 2 }
            let expectedIssue = if scenario == "interrupted-submission" {
                "Submission was interrupted. Check the Agent terminal; this message was not sent again."
            } else if protected {
                originalIssue
            } else {
                AgentWorkflowInspectionUnavailable.messageWaitReason
            }
            let failed = try #require(try await f.support.interaction.store.message(f.message.id))
            #expect(failed.issue == expectedIssue)
            let live = try #require(try await f.support.catalog.snapshot(refresh: true).first)
            #expect(try await f.support.interaction.chatInputStatus(for: live.agentID, following: live).pending != nil)
            unavailable.setValue(false)
            try await wait { inspections.value >= 3 }
            try await wait { try await f.support.interaction.store.message(f.message.id)?.issue == (protected ? expectedIssue : nil) }
            let recovered = try #require(try await f.support.interaction.store.message(f.message.id))
            #expect(recovered.status == (status == .awaitingAcceptance ? .uncertain : status))
            #expect(recovered.answer == nil && recovered.completedAt == nil)
            let blocked = try await f.support.interaction.chatInputStatus(for: live.agentID, following: live).pending != nil
            #expect(blocked == (protected || resumed))
            if protected {
                await #expect(throws: AgentWorkflowError.self) {
                    try await f.support.interaction.sendChat(id: UUID(), instance: live, text: "Follow up", followUp: true)
                }
            } else if !resumed {
                try await f.support.interaction.sendChat(id: UUID(), instance: live, text: "Follow up", followUp: true)
                #expect(f.support.nativeWrites == ["Follow up"])
            }
            #expect(f.support.writes.isEmpty)
            if protected || resumed {
                #expect(f.support.nativeWrites.isEmpty)
            }
        } catch {
            try await f.support.cleanup()
            throw error
        }
        try await f.support.cleanup()
    }

    @Test
    func successfulVerificationDoesNotClearAnotherMessagesWarning() async throws {
        let f = try await fixture(finished: false, issue: AgentWorkflowInspectionUnavailable().localizedDescription)
        do {
            var other = AgentMessage(instance: f.instance, text: "Other task")
            let path = try transcript(f.support, instance: f.instance, turn: "other", finished: true)
            other.chatDelivery = .turn
            other.status = .running
            other.issue = AgentWorkflowInspectionUnavailable.messageWaitReason
            other.nativeEvent = .init(kind: .submitted, nativeTurnID: "other", transcriptPath: path.path, text: other.prompt)
            try await f.support.interaction.store.importMessage(other)
            let syncs = LockIsolated(0)
            f.support.synchronizeEvents = {
                syncs.withValue { $0 += 1 }
                throw AgentWorkflowInspectionUnavailable()
            }
            try await f.support.restartInteraction(verificationTimeout: .seconds(10))
            try await wait { syncs.value >= 3 }
            #expect(try await f.support.interaction.store.message(f.message.id)?.issue == nil)
            #expect(try await f.support.interaction.store.message(other.id)?.issue != nil)
            #expect(try await f.support.interaction.chatInputStatus(for: f.instance.agentID, following: f.instance).pending != nil)
            await #expect(throws: AgentWorkflowError.self) {
                try await f.support.interaction.sendChat(id: UUID(), instance: f.instance, text: "Follow up", followUp: true)
            }
            #expect(f.support.nativeWrites.isEmpty && f.support.writes.isEmpty)
        } catch {
            try await f.support.cleanup()
            throw error
        }
        try await f.support.cleanup()
    }

    private struct Fixture {
        let support: AgentInteractionTestSupport
        let instance: AgentWorkflowInstance
        let message: AgentMessage
    }

    private func fixture(finished: Bool, status: AgentWorkflowInvocationStatus = .running, issue: String? = nil) async throws -> Fixture {
        let support = try await AgentInteractionTestSupport(nativeChat: true)
        do {
            _ = try support.create(UUID(), pluginID: "codex", title: "Chat", directory: support.root.path)
            support.observations[0].readiness = .busy
            let instance = try #require(try await support.catalog.snapshot(refresh: true).first)
            let path = try transcript(support, instance: instance, turn: "turn", finished: finished)
            var message = AgentMessage(instance: instance, text: "Task")
            message.chatDelivery = .turn
            message.status = status
            message.issue = issue
            message.nativeEvent = .init(kind: .submitted, nativeTurnID: "turn", transcriptPath: path.path, text: message.prompt)
            try await support.interaction.store.insert(message)
            support.replyProvider = { _ in CodexPluginCore() }
            return .init(support: support, instance: instance, message: message)
        } catch {
            try await support.cleanup()
            throw error
        }
    }

    private func transcript(_ support: AgentInteractionTestSupport, instance: AgentWorkflowInstance, turn: String, finished: Bool) throws -> URL {
        let path = support.root.appendingPathComponent("\(turn).jsonl")
        var rows: [[String: Any]] = [
            ["type": "session_meta", "payload": ["id": instance.conversationID]],
            ["type": "event_msg", "payload": ["type": "task_started", "turn_id": turn]],
        ]
        if finished {
            rows.append(["type": "event_msg", "payload": ["type": "task_complete", "turn_id": turn, "last_agent_message": "Final reply"]])
        }
        try FileManager.default.createDirectory(at: support.root, withIntermediateDirectories: true)
        try rows.reduce(into: Data()) { data, row in
            try data.append(JSONSerialization.data(withJSONObject: row))
            data.append(10)
        }.write(to: path)
        return path
    }

    private func wait(_ condition: () async throws -> Bool) async throws {
        for _ in 0..<400 {
            if try await condition() {
                return
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw AgentWorkflowError("The expected inspection state was not observed")
    }
}
