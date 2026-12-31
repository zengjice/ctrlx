import CtrlxServerWorkflowsTestSupport
import CtrlxCore
import CtrlxEncryption
import CtrlxNetworking
import Dependencies
import Foundation
import Testing
@testable import CtrlxServerCore
@testable import CtrlxServerWorkflows
@testable import CtrlxServerRuntime

@MainActor
struct FeishuDelegationTests {
    private func completed(_ instance: AgentWorkflowInstance, in f: AgentInteractionTestSupport? = nil, text: String = "request", answer: String = "parent reply", id: UUID = UUID()) throws -> AgentMessage {
        var message = AgentMessage(id: id, instance: instance, text: text)
        message.status = .succeeded
        message.answer = answer
        message.completedAt = Date()
        let path: String
        if let f {
            let file = f.root.appendingPathComponent(id.uuidString).appendingPathExtension("jsonl")
            try (JSONEncoder().encode(["id": id.uuidString, "turn": id.uuidString, "final": answer]) + Data([10])).write(to: file)
            path = file.path
        } else {
            path = "test"
        }
        message.nativeEvent = .init(kind: .stopCandidate, nativeTurnID: id.uuidString, transcriptPath: path, text: answer)
        return message
    }

    private func host(_ f: AgentInteractionTestSupport, main: OrbieService, messages: [AgentMessage]) async throws -> AppCoordinator {
        var record = try #require(main.record)
        record.messageIDs = messages.filter { $0.agentID == main.instance?.agentID }.map(\.id)
        record.pendingMessageID = nil
        for message in messages {
            if try await f.interaction.store.message(message.id) != nil {
                try await f.interaction.store.update(message.id) { $0 = message }
            } else {
                try await f.interaction.store.insert(message)
            }
        }
        try await OrbieStore(paths: f.paths, hostID: f.hostID).save(record)
        let reopened = OrbieService(
            store: .init(paths: f.paths, hostID: f.hostID),
            interaction: f.interaction,
            launch: { _ in throw FeishuError.invalidState },
            locateCreation: { _ in nil }
        )
        await reopened.refresh(inspect: false)
        return withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
        } operation: {
            let host = AppCoordinator()
            host.agentRuntimeCatalog = f.catalog
            host.agentMessages = f.interaction
            host.orbie = reopened
            return host
        }
    }

    private func request(_ parent: AgentMessage, main: OrbieService) -> FeishuRequest {
        var request = FeishuRequest(sourceID: "om_request", senderID: "ou_owner", digest: "digest", received: Date())
        request.id = parent.id
        request.instance = parent.instance
        request.creationID = main.record?.creation?.id
        return request
    }

    private func link(_ parent: inout AgentMessage, child: AgentMessage, summarize: Bool) {
        parent.delegations = [.init(requestID: UUID(), messageID: child.id, fingerprint: Data([1]), notify: true, summarize: summarize, target: child.agentID)]
    }

    private func childInstance(_ f: AgentInteractionTestSupport) async throws -> AgentWorkflowInstance {
        let orbiters = await f.orbiters()
        orbiters.draft = .init(title: "Expert", goal: "Inspect the delegated task", directory: f.root.path)
        let id = try await orbiters.create(pluginID: "codex", providerID: nil)
        let record = try #require(orbiters.record(forChatID: id))
        return try #require(orbiters.currentInstance(record))
    }

    @Test
    func waitsForSummaryReservationAndWriteThenDeliversTheSummary() async throws {
        let f = try await AgentInteractionTestSupport(), main = await f.orbie()
        try await main.create(pluginID: "codex", providerID: nil)
        let instance = try #require(main.instance), child = try completed(await childInstance(f), answer: "child result")
        var parent = try completed(instance, in: f)
        link(&parent, child: child, summarize: true)
        let host = try await host(f, main: main, messages: [parent, child]), request = request(parent, main: main)
        let beforeReservation = try await host.feishuReply(request)
        #expect(!beforeReservation.terminal && beforeReservation.text.contains("等待 Orbie 汇总"))
        let interaction = try #require(f.interaction)
        let summaryID = try #require(try await interaction.store.consumeDelegations(parent.id) { try? await interaction.currentSubmission(of: $0) }?.summary?.id)
        let beforeWrite = try await host.feishuReply(request)
        #expect(!beforeWrite.terminal && beforeWrite.text.contains("等待 Orbie 汇总"))
        var summary = try completed(instance, answer: "final summary", id: summaryID)
        summary.summaryOf = parent.id
        let latestParent = try #require(try await f.interaction.store.message(parent.id))
        let updated = try await self.host(f, main: main, messages: [latestParent, child, summary])
        let final = try await updated.feishuReply(request)
        #expect(final.terminal && final.text.contains("final summary"))
        try await f.cleanup()
    }

    @Test
    func followsRetryDelegationsAndTheirOwnSummaryWithoutChangingSourceID() async throws {
        let f = try await AgentInteractionTestSupport(), main = await f.orbie()
        try await main.create(pluginID: "codex", providerID: nil)
        let instance = try #require(main.instance)
        var original = try completed(instance, answer: "old answer"), retry = try completed(instance, in: f, answer: "retry answer")
        original.status = .failed
        original.recovery = .init(retryMessageID: retry.id, phase: .completed)
        retry.retryOf = original.id
        var child = try completed(await childInstance(f), answer: "child result")
        child.status = .running
        link(&retry, child: child, summarize: true)
        let host = try await host(f, main: main, messages: [original, retry, child]), request = request(original, main: main)
        let running = try await host.feishuReply(request)
        #expect(!running.terminal && running.text.contains("1 项进行中"))
        child.status = .succeeded
        try await f.interaction.store.update(child.id) { $0.status = .succeeded }
        let interaction = try #require(f.interaction)
        let summaryID = try #require(try await interaction.store.consumeDelegations(retry.id) { try? await interaction.currentSubmission(of: $0) }?.summary?.id)
        let reserved = try await host.feishuReply(request)
        #expect(!reserved.terminal)
        var summary = try completed(instance, answer: "retry delegation summary", id: summaryID)
        summary.summaryOf = retry.id
        retry = try #require(try await f.interaction.store.message(retry.id))
        let updated = try await self.host(f, main: main, messages: [original, retry, child, summary])
        let final = try await updated.feishuReply(request)
        #expect(final.terminal && final.text.contains("retry delegation summary") && !final.text.contains("old answer"))
        #expect(request.id == original.id)
        // A forged retry must never supply another conversation's answer.
        try await f.interaction.store.update(retry.id) { $0.retryOf = UUID() }
        let invalid = try await updated.feishuReply(request)
        #expect(invalid.terminal && invalid.text.contains("恢复未完成") && !invalid.text.contains("retry delegation summary"))
        try await f.cleanup()
    }

    @Test(arguments: [RichChatMessage.Recovery.Phase.restarting, .resending, .failed, .interrupted, .completed])
    func distinguishesRecoveryInProgressFromMissingRetriesForParentAndSummary(phase: RichChatMessage.Recovery.Phase) async throws {
        let f = try await AgentInteractionTestSupport(), main = await f.orbie()
        try await main.create(pluginID: "codex", providerID: nil)
        let instance = try #require(main.instance)
        var parent = try completed(instance)
        parent.status = .failed
        parent.recovery = .init(retryMessageID: UUID(), phase: phase)
        let host = try await host(f, main: main, messages: [parent]), request = request(parent, main: main)
        let waiting = phase == .restarting || phase == .resending
        let reply = try await host.feishuReply(request)
        #expect(reply.terminal == !waiting)
        #expect(reply.text.contains(waiting ? "正在核对或恢复" : "恢复未完成"))
        parent.recovery = nil
        parent.status = .succeeded
        var summary = try completed(instance, answer: "unverified summary")
        summary.status = .failed
        summary.summaryOf = parent.id
        summary.recovery = .init(retryMessageID: UUID(), phase: phase)
        parent.delegationSummaryID = summary.id
        let updated = try await self.host(f, main: main, messages: [parent, summary])
        let summaryReply = try await updated.feishuReply(request)
        #expect(summaryReply.terminal == !waiting)
        #expect(summaryReply.text.contains(waiting ? "等待 Orbie 汇总" : "汇总未确认"))
        #expect(!summaryReply.text.contains("unverified summary"))
        try await f.cleanup()
    }

    @Test
    func noSummaryAndFailedSummaryReservationCanFinishWithoutWaitingForever() async throws {
        let f = try await AgentInteractionTestSupport(), main = await f.orbie()
        try await main.create(pluginID: "codex", providerID: nil)
        let instance = try #require(main.instance), child = try completed(await childInstance(f))
        var failedSummarized = try completed(child.instance, answer: "failed child")
        failedSummarized.status = .failed
        var parent = try completed(instance)
        parent.delegations = [
            .init(requestID: UUID(), messageID: failedSummarized.id, fingerprint: Data([1]), notify: true, summarize: true, target: failedSummarized.agentID),
            .init(requestID: UUID(), messageID: child.id, fingerprint: Data([2]), notify: true, summarize: false, target: child.agentID),
        ]
        let host = try await host(f, main: main, messages: [parent, failedSummarized, child]), request = request(parent, main: main)
        let mixed = try await host.feishuReply(request)
        #expect(mixed.terminal && !mixed.text.contains("等待 Orbie 汇总") && !mixed.text.contains("汇总未确认"))
        try await f.interaction.store.update(parent.id) { $0.delegationSummaryID = UUID()
            $0.delegationNotified = true
        }
        let unconfirmed = try await host.feishuReply(request)
        #expect(unconfirmed.terminal && unconfirmed.text.contains("汇总未确认"))
        try await f.cleanup()
    }
}
