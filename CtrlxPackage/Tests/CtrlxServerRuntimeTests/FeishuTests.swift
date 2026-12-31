import CtrlxServerWorkflowsTestSupport
import ConcurrencyExtras
import CtrlxCore
import CtrlxEncryption
import CtrlxNetworking
import Dependencies
import Foundation
import Testing
@testable import CtrlxServerCore
@testable import CtrlxServerWorkflows
@testable import CtrlxServerRuntime

private actor FeishuRecorder {
    var commands: [FeishuCommand] = []
    var deliveryAttempts = 0
    private var continuation: AsyncThrowingStream<FeishuEvent, any Error>.Continuation?
    private var writable = false
    private var failure: FeishuError?

    func start() -> AsyncThrowingStream<FeishuEvent, any Error> {
        let stream = AsyncThrowingStream<FeishuEvent, any Error>.makeStream()
        continuation = stream.continuation
        writable = true
        return stream.stream
    }

    func send(_ command: FeishuCommand) throws {
        if command.type == "deliver" {
            deliveryAttempts += 1
            if let failure {
                self.failure = nil
                throw failure
            }
        }
        guard writable else { throw FeishuError.notWritten }
        commands.append(command)
    }

    func failNextDelivery(_ error: FeishuError) {
        failure = error
    }

    func exit() {
        writable = false
        continuation?.finish(throwing: FeishuError.transport)
        continuation = nil
    }

    func stop() {
        writable = false
        continuation?.finish()
        continuation = nil
    }

    func last(_ type: String) -> FeishuCommand? {
        commands.last { $0.type == type }
    }

    func count(_ type: String) -> Int {
        commands.filter { $0.type == type }.count
    }

    var client: FeishuChannelClient {
        FeishuChannelClient(start: { await self.start() }, send: { try await self.send($0) }, stop: { await self.stop() })
    }
}

@MainActor
struct FeishuTests {
    private func host(_ f: AgentInteractionTestSupport, _ orbie: OrbieService) -> AppCoordinator {
        withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
        } operation: {
            let host = AppCoordinator()
            host.agentRuntimeCatalog = f.catalog
            host.agentMessages = f.interaction
            host.orbie = orbie
            return host
        }
    }

    private func service(_ f: AgentInteractionTestSupport, host: AppCoordinator, recorder: FeishuRecorder, secrets: SecretsService, now: @escaping @Sendable () -> Date = { Date() }, onRead: @escaping () -> Void = { }, changes: @escaping () async -> AsyncStream<Void> = { AsyncStream { $0.finish() } }) async -> FeishuService {
        let client = FeishuOrbieClient(snapshot: {
            try #require(try await host.handleOrbieChat(.init(.snapshot(conversationID: "orbie", endingAt: nil))).snapshot)
        }, send: { try await host.handleOrbieChat($0) }, read: {
            onRead()
            return try await host.feishuReply($0)
        }, stop: { request in
            try await host.stopFeishuRequest(request)
        }, changes: changes)
        let channel = await recorder.client
        return withDependencies { $0[SecretsService.self] = secrets } operation: {
            FeishuService(hostID: f.hostID, file: f.root.appendingPathComponent("feishu.json"), orbie: client, channel: channel, now: now)
        }
    }

    private func message(_ text: String, id: String = "om_request", reply: String? = nil) -> FeishuInbound {
        .init(messageId: id, chatId: "oc_owner", chatType: "p2p", senderId: "ou_owner", senderType: "user", createTime: Date().timeIntervalSince1970 * 1_000 + 1, text: text, rawContentType: "text", hasResources: false, replyToMessageId: reply)
    }

    private func receive(_ message: FeishuInbound, service: FeishuService, recorder: FeishuRecorder) async throws {
        let command = try #require(await recorder.last("connect"))
        await service.receive(.init(version: 1, type: "inbound", generation: command.generation, inbound: message))
    }

    private func bind(_ service: FeishuService, recorder: FeishuRecorder) async throws {
        await service.configure(appID: "cli_test", secret: "secret")
        try await connected(service, recorder: recorder)
        let code = try #require(service.pairingCode)
        try await receive(message("/pair " + code, id: "om_pair"), service: service, recorder: recorder)
        #expect(service.state.binding == nil)
        #expect(service.candidate?.senderId == "ou_owner")
        await service.confirmPairing()
        try await connected(service, recorder: recorder)
        #expect(service.state.binding?.ownerID == "ou_owner")
    }

    private func connected(_ service: FeishuService, recorder: FeishuRecorder) async throws {
        let command = try #require(await recorder.last("connect"))
        await service.receive(.init(version: 1, type: "connection", generation: command.generation, status: "connected"))
    }

    private func restarted(after generation: UUID, recorder: FeishuRecorder) async throws -> FeishuCommand {
        for _ in 0..<500 {
            if let command = await recorder.last("connect"), command.generation != generation {
                return command
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw FeishuError.transport
    }

    private func disconnected(_ service: FeishuService) async throws {
        for _ in 0..<100 {
            if service.status == "Disconnected" {
                return
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw FeishuError.transport
    }

    private func acknowledge(_ service: FeishuService, recorder: FeishuRecorder, textOnly: Bool? = nil) async throws {
        let delivery = try #require(await recorder.last("deliver"))
        await service.receive(.init(version: 1, type: "deliveryResult", generation: delivery.generation, status: "ok", deliveryID: delivery.deliveryID, revision: delivery.revision, cardID: "om_card", textOnly: textOnly))
    }

    private func removeTimingMetadata(_ f: AgentInteractionTestSupport) async throws {
        let store = FeishuStore(file: f.root.appendingPathComponent("feishu.json"))
        var state = try await store.load()
        for index in state.requests.indices {
            state.requests[index].timingStartedAt = nil
            state.requests[index].lastProgressAt = nil
            state.requests[index].observedCompletionAt = nil
        }
        try await store.save(state)
    }

    @Test
    func bindsOnlyAfterConfirmationAndUsesExistingOrbiePromptAndDraft() async throws {
        let f = try await AgentInteractionTestSupport(), recorder = FeishuRecorder()
        let orbie = await f.orbie()
        try await orbie.create(pluginID: "codex", providerID: nil)
        orbie.draft = "Mac draft"
        let host = host(f, orbie), secrets = SecretsService.inMemory()
        let service = await service(f, host: host, recorder: recorder, secrets: secrets)
        try await bind(service, recorder: recorder)
        var untrusted = message("should not execute")
        for field in 0..<4 {
            untrusted = message("should not execute", id: "om_reject\(field)")
            switch field {
            case 0: untrusted.chatType = "group"
            case 1: untrusted.senderId = "ou_other"
            case 2: untrusted.senderType = nil
            default: untrusted.createTime = 1
            }
            try await receive(untrusted, service: service, recorder: recorder)
        }
        #expect(f.writes.isEmpty)
        let request = message("Find prior work")
        try await receive(request, service: service, recorder: recorder)
        try await receive(request, service: service, recorder: recorder)
        let id = try #require(service.state.requests.first?.id)
        #expect(f.writes == ["Find prior work\n\n[CtrlX message: \(id.uuidString)]"])
        #expect(orbie.draft == "Mac draft")
        #expect(service.state.requests.count == 1)
        await service.shutdown()
        let reopened = await self.service(f, host: host, recorder: recorder, secrets: secrets)
        await reopened.start()
        try await connected(reopened, recorder: recorder)
        #expect(reopened.state.requests.first?.id == id)
        try await receive(message("Find prior work"), service: reopened, recorder: recorder)
        #expect(f.writes.count == 1)
        await reopened.shutdown()
        try await f.cleanup()
    }

    @Test
    func resultsStayPinnedAcrossPagesAndResetRejectsOldRequests() async throws {
        let f = try await AgentInteractionTestSupport(), recorder = FeishuRecorder()
        let orbie = await f.orbie()
        try await orbie.create(pluginID: "codex", providerID: nil)
        let host = host(f, orbie)
        let service = await service(f, host: host, recorder: recorder, secrets: .inMemory())
        try await bind(service, recorder: recorder)
        try await receive(message("Feishu request"), service: service, recorder: recorder)
        let request = try #require(service.state.requests.first)
        let original = try #require(try await f.interaction.store.message(request.id))
        try await f.complete(original, answer: "Feishu-only answer")
        await orbie.refresh()
        for i in 0..<5 {
            orbie.draft = "Other device \(i)"
            await orbie.send()
            try await f.complete(#require(orbie.messages.last), answer: "Other device answer \(i)")
            await orbie.refresh()
        }
        let reply = try await host.feishuReply(request)
        #expect(reply.terminal)
        #expect(reply.text.contains("Feishu-only answer") && !reply.text.contains("Other device"))
        var stale = request
        stale.creationID = UUID()
        await #expect(throws: FeishuError.self) { try await host.feishuReply(stale) }
        await service.shutdown()
        try await f.cleanup()
    }

    @Test
    func busyRequestsAreNotQueuedAndStopRequiresAValidReference() async throws {
        let f = try await AgentInteractionTestSupport(), recorder = FeishuRecorder()
        let orbie = await f.orbie()
        try await orbie.create(pluginID: "codex", providerID: nil)
        let host = host(f, orbie)
        let service = await service(f, host: host, recorder: recorder, secrets: .inMemory())
        try await bind(service, recorder: recorder)
        try await receive(message("first"), service: service, recorder: recorder)
        let id = try #require(service.state.requests.first?.id)
        try await receive(message("second", id: "om_second"), service: service, recorder: recorder)
        #expect(f.writes.count == 1 && service.state.requests.last?.rejected == true)
        try await receive(message("/stop", id: "om_badstop"), service: service, recorder: recorder)
        #expect(try await f.interaction.store.message(id)?.isPending == true)
        try await receive(message("/stop", id: "om_stop", reply: "om_request"), service: service, recorder: recorder)
        #expect(try await f.interaction.store.message(id)?.status == .cancelled)
        #expect(f.writes.count == 1)
        await service.unlink()
        try await receive(message("after unlink", id: "om_revoked"), service: service, recorder: recorder)
        #expect(f.writes.count == 1 && service.state.binding == nil)
        try await f.cleanup()
    }

    @Test
    func completedReplyUsesTheOriginalCardAndUnlinkRevokesLateEvents() async throws {
        let f = try await AgentInteractionTestSupport(), recorder = FeishuRecorder()
        let orbie = await f.orbie()
        try await orbie.create(pluginID: "codex", providerID: nil)
        let host = host(f, orbie)
        let service = await service(f, host: host, recorder: recorder, secrets: .inMemory())
        try await bind(service, recorder: recorder)
        try await receive(message("complete this"), service: service, recorder: recorder)
        let request = try #require(service.state.requests.first)
        try await acknowledge(service, recorder: recorder)
        #expect(service.state.requests.first?.cardID == "om_card")
        try await f.complete(#require(try await f.interaction.store.message(request.id)), answer: "specific reply")
        await orbie.refresh()
        await service.refresh()
        let delivery = try #require(await recorder.last("deliver"))
        #expect(delivery.cardID == "om_card")
        #expect(delivery.text?.contains("specific reply") == true)
        #expect(delivery.final == true)
        try await acknowledge(service, recorder: recorder)
        #expect(service.state.requests.first?.terminal == true)
        await service.unlink()
        await service.receive(.init(version: 1, type: "inbound", generation: delivery.generation, inbound: message("late", id: "om_late")))
        #expect(f.writes.count == 1 && service.state.requests.isEmpty)
        try await f.cleanup()
    }

    @Test
    func unknownDeliveryCannotResubmitAndStateFailureStopsBeforeNativeWrite() async throws {
        let f = try await AgentInteractionTestSupport(), recorder = FeishuRecorder()
        let orbie = await f.orbie()
        try await orbie.create(pluginID: "codex", providerID: nil)
        let host = host(f, orbie)
        let service = await service(f, host: host, recorder: recorder, secrets: .inMemory())
        try await bind(service, recorder: recorder)
        try await receive(message("first"), service: service, recorder: recorder)
        let delivery = try #require(await recorder.last("deliver"))
        await service.receive(.init(version: 1, type: "deliveryResult", generation: delivery.generation, status: "unknown", deliveryID: delivery.deliveryID, revision: delivery.revision))
        try await receive(message("first"), service: service, recorder: recorder)
        await service.refresh()
        #expect(f.writes.count == 1)
        let file = f.root.appendingPathComponent("feishu.json")
        try FileManager.default.moveItem(at: file, to: f.root.appendingPathComponent("saved-feishu.json"))
        try FileManager.default.createDirectory(at: file, withIntermediateDirectories: false)
        try await receive(message("must not write", id: "om_disk_failure"), service: service, recorder: recorder)
        #expect(!service.state.enabled && f.writes.count == 1)
        await service.shutdown()
        try await f.cleanup()
    }

    @Test
    func pairingCommandsRemainControlMessagesAfterBinding() async throws {
        let f = try await AgentInteractionTestSupport(), recorder = FeishuRecorder()
        let orbie = await f.orbie()
        try await orbie.create(pluginID: "codex", providerID: nil)
        let host = host(f, orbie), service = await service(f, host: host, recorder: recorder, secrets: .inMemory())
        try await bind(service, recorder: recorder)
        for (index, text) in ["/pair code", "/pair", "  /pair expired  "].enumerated() {
            try await receive(message(text, id: "om_pair_again\(index)"), service: service, recorder: recorder)
        }
        #expect(f.writes.isEmpty && orbie.record?.messageIDs.isEmpty == true)
        try await receive(message("normal text"), service: service, recorder: recorder)
        #expect(f.writes.count == 1)
        await service.shutdown()
        try await f.cleanup()
    }

    @Test(arguments: [false, true], [false, true])
    func textCreationWithUnknownReceiptNeverRetriesAnExistingCard(alreadyTextOnly: Bool, lostEvent: Bool) async throws {
        let f = try await AgentInteractionTestSupport(), recorder = FeishuRecorder()
        let orbie = await f.orbie()
        try await orbie.create(pluginID: "codex", providerID: nil)
        let host = host(f, orbie), secrets = SecretsService.inMemory()
        let service = await service(f, host: host, recorder: recorder, secrets: secrets)
        try await bind(service, recorder: recorder)
        try await receive(message("request"), service: service, recorder: recorder)
        try await acknowledge(service, recorder: recorder, textOnly: alreadyTextOnly)
        let request = try #require(service.state.requests.first)
        try await f.complete(#require(try await f.interaction.store.message(request.id)))
        await orbie.refresh()
        await service.refresh()
        let delivery = try #require(await recorder.last("deliver")), count = await recorder.count("deliver")
        let completion = try #require(service.state.requests.first?.observedCompletionAt)
        #expect(delivery.cardID == "om_card")
        if !lostEvent {
            await service.receive(.init(version: 1, type: "deliveryResult", generation: delivery.generation, status: "unknown", deliveryID: delivery.deliveryID, revision: delivery.revision, textOnly: true, deliveryKind: .textCreate))
        }
        for _ in 0..<3 {
            await service.refresh()
        }
        #expect(await recorder.count("deliver") == count)
        #expect(service.state.requests.first?.deliveryUnknown == true)
        await service.shutdown()
        let reopened = await self.service(f, host: host, recorder: recorder, secrets: secrets)
        await reopened.start()
        try await connected(reopened, recorder: recorder)
        await reopened.refresh()
        #expect(await recorder.count("deliver") == count && f.writes.count == 1)
        #expect(reopened.state.requests.first?.observedCompletionAt == completion)
        await reopened.shutdown()
        try await f.cleanup()
    }

    @Test(arguments: ["rate_limited", "unknown"])
    func cardRetryPersistsDeadlineAcrossReconnectAndAllowsLaterUpdate(result: String) async throws {
        let f = try await AgentInteractionTestSupport(), recorder = FeishuRecorder()
        let orbie = await f.orbie()
        try await orbie.create(pluginID: "codex", providerID: nil)
        let host = host(f, orbie), secrets = SecretsService.inMemory(), time = LockIsolated(Date())
        let service = await service(f, host: host, recorder: recorder, secrets: secrets, now: { time.value })
        try await bind(service, recorder: recorder)
        try await receive(message("request"), service: service, recorder: recorder)
        try await acknowledge(service, recorder: recorder)
        try await f.complete(#require(orbie.messages.last), answer: "final")
        await orbie.refresh()
        await service.refresh()
        let delivery = try #require(await recorder.last("deliver")), count = await recorder.count("deliver")
        let completion = try #require(service.state.requests.first?.observedCompletionAt)
        await service.receive(.init(version: 1, type: "deliveryResult", generation: delivery.generation, status: result, deliveryID: delivery.deliveryID, revision: delivery.revision, deliveryKind: .cardUpdate, retryAfter: result == "rate_limited" ? 12 : nil))
        for _ in 0..<3 {
            await service.refresh()
        }
        #expect(await recorder.count("deliver") == count)
        let delay: TimeInterval = result == "rate_limited" ? 12 : 2
        #expect(service.state.requests.first?.nextAttemptAt == time.value.addingTimeInterval(delay))
        await service.shutdown()
        let reopened = await self.service(f, host: host, recorder: recorder, secrets: secrets, now: { time.value })
        await reopened.start()
        try await connected(reopened, recorder: recorder)
        await reopened.refresh()
        #expect(await recorder.count("deliver") == count)
        time.withValue { $0 = $0.addingTimeInterval(delay) }
        await reopened.refresh()
        #expect(await recorder.count("deliver") == count + 1)
        #expect(reopened.state.requests.first?.observedCompletionAt == completion)
        #expect(await recorder.last("deliver")?.text == delivery.text)
        try await acknowledge(reopened, recorder: recorder)
        #expect(reopened.state.requests.first?.terminal == true && f.writes.count == 1)
        await reopened.shutdown()
        try await f.cleanup()
    }

    @Test
    func manualDisableCancelsPushesButKeepsQueriesAndNewRequests() async throws {
        let f = try await AgentInteractionTestSupport(), recorder = FeishuRecorder()
        let orbie = await f.orbie()
        try await orbie.create(pluginID: "codex", providerID: nil)
        let host = host(f, orbie), secrets = SecretsService.inMemory()
        let service = await service(f, host: host, recorder: recorder, secrets: secrets)
        try await bind(service, recorder: recorder)
        try await receive(message("first"), service: service, recorder: recorder)
        try await acknowledge(service, recorder: recorder)
        let count = await recorder.count("deliver")
        await service.disable()
        try await f.complete(#require(orbie.messages.last), answer: "finished while disabled")
        await orbie.refresh()
        await service.shutdown()
        let reopened = await self.service(f, host: host, recorder: recorder, secrets: secrets)
        await reopened.start()
        try await connected(reopened, recorder: recorder)
        await reopened.reconnect()
        try await connected(reopened, recorder: recorder)
        await reopened.refresh()
        #expect(await recorder.count("deliver") == count)
        #expect(reopened.state.requests.first?.automaticDeliveryCancelled == true)
        try await receive(message("/status", id: "om_query", reply: "om_request"), service: reopened, recorder: recorder)
        #expect(await recorder.last("deliver")?.text?.contains("finished while disabled") == true)
        try await receive(message("new request", id: "om_new"), service: reopened, recorder: recorder)
        #expect(f.writes.count == 2)
        await reopened.shutdown()
        try await f.cleanup()
    }

    @Test(arguments: [false, true], ["recovered", "ineligible", "restartFailed"])
    func authenticationEligibilityCheckKeepsTheOriginalCardTracked(failure: Bool, outcome: String) async throws {
        let f = try await AgentInteractionTestSupport(), recorder = FeishuRecorder(), time = LockIsolated(Date())
        let main = await f.orbie()
        try await main.create(pluginID: "codex", providerID: nil)
        let host = host(f, main), service = await service(f, host: host, recorder: recorder, secrets: .inMemory(), now: { time.value })
        let eligibility = AsyncStream<Void>.makeStream(), entered = LockIsolated(false)
        let store = await f.interaction.store
        let recovery = AgentMessageAutoResume(file: f.root.appendingPathComponent("automatic-resume.json"), store: store, eligible: { message in
            guard message.authenticationFailed, message.retryOf == nil else { return false }
            entered.setValue(true)
            for await _ in eligibility.stream {
                break
            }
            return outcome != "ineligible"
        }, restart: { original, retryID, resending in
            guard outcome != "restartFailed" else { throw FeishuError.invalidState }
            try await resending()
            try await main.send(text: original.text, id: retryID, expected: original.instance, automaticRetryOf: original.id)
            let retry = try #require(try await store.message(retryID))
            try await f.complete(retry, answer: "recovered answer")
        }, onFailure: { Issue.record(Comment(rawValue: $0)) })
        f.onCompleted = { await recovery.completed($0) }
        try await bind(service, recorder: recorder)
        try await receive(message("recover this"), service: service, recorder: recorder)
        try await acknowledge(service, recorder: recorder)
        let request = try #require(service.state.requests.first)
        let original = try #require(try await store.message(request.id))
        try await f.complete(original, answer: "Your access token could not be refreshed because you have since logged out or signed in to another account. Please sign in again.", failure: failure)
        for _ in 0..<200 {
            if entered.value {
                break
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(entered.value)
        #expect(await store.checkingRecovery.contains(request.id))
        time.setValue(request.received.addingTimeInterval(3))
        await service.refresh()
        let waiting = try #require(await recorder.last("deliver"))
        #expect(waiting.cardID == "om_card" && waiting.final == false)
        #expect(waiting.text?.contains("正在核对或恢复") == true)
        try await acknowledge(service, recorder: recorder)
        #expect(service.state.requests.first?.terminal == false)
        eligibility.continuation.yield(())
        eligibility.continuation.finish()
        for _ in 0..<200 {
            if await !store.checkingRecovery.contains(request.id) {
                break
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(await !store.checkingRecovery.contains(request.id))
        await main.refresh()
        await service.refresh()
        let final = try #require(await recorder.last("deliver"))
        #expect(final.cardID == "om_card" && final.final == true)
        #expect(final.text?.contains("等待耗时 3 秒") == true)
        #expect(final.text?.contains(outcome == "recovered" ? "recovered answer" : outcome == "ineligible" ? "需要登录" : "恢复未完成") == true)
        try await acknowledge(service, recorder: recorder)
        #expect(service.state.requests.first?.terminal == true)
        #expect(f.writes.count == (outcome == "recovered" ? 2 : 1))
        await service.shutdown()
        try await f.cleanup()
    }

    @Test
    func lostProgressReceiptCanUpdateTheSameCardAfterRestart() async throws {
        let f = try await AgentInteractionTestSupport(), recorder = FeishuRecorder(), time = LockIsolated(Date())
        let main = await f.orbie()
        try await main.create(pluginID: "codex", providerID: nil)
        let host = host(f, main), secrets = SecretsService.inMemory()
        let service = await service(f, host: host, recorder: recorder, secrets: secrets, now: { time.value })
        try await bind(service, recorder: recorder)
        try await receive(message("request"), service: service, recorder: recorder)
        try await acknowledge(service, recorder: recorder)
        let request = try #require(service.state.requests.first)
        try await f.interaction.store.update(request.id) { $0.status = .running }
        time.setValue(request.received.addingTimeInterval(3))
        await service.refresh()
        let progress = try #require(await recorder.last("deliver")), count = await recorder.count("deliver")
        #expect(progress.cardID == "om_card" && progress.final == false)
        // Lose the whole deliveryResult event, then complete while the Host is offline.
        await service.shutdown()
        try await f.complete(#require(try await f.interaction.store.message(request.id)), answer: "finished offline")
        await main.refresh()
        let reopened = await self.service(f, host: host, recorder: recorder, secrets: secrets, now: { time.value })
        await reopened.start()
        try await connected(reopened, recorder: recorder)
        await reopened.refresh()
        let final = try #require(await recorder.last("deliver"))
        #expect(await recorder.count("deliver") == count + 1)
        #expect(final.cardID == "om_card" && final.final == true && final.text?.contains("finished offline") == true)
        try await acknowledge(reopened, recorder: recorder)
        #expect(reopened.state.requests.first?.terminal == true && f.writes.count == 1)
        await reopened.shutdown()
        try await f.cleanup()
    }

    @Test(arguments: [false, true])
    func unknownCreationStopsPollingAndExpiresWithoutNewInbound(expireAtStartup: Bool) async throws {
        let f = try await AgentInteractionTestSupport(), recorder = FeishuRecorder(), reads = LockIsolated(0), time = LockIsolated(Date())
        let main = await f.orbie()
        try await main.create(pluginID: "codex", providerID: nil)
        let host = host(f, main), secrets = SecretsService.inMemory()
        let service = await service(f, host: host, recorder: recorder, secrets: secrets, now: { time.value }, onRead: { reads.withValue { $0 += 1 } })
        try await bind(service, recorder: recorder)
        try await receive(message("request"), service: service, recorder: recorder)
        let request = try #require(service.state.requests.first), count = await recorder.count("deliver")
        try await f.complete(#require(try await f.interaction.store.message(request.id)), answer: "manually queryable")
        await main.refresh()
        let baseline = reads.value
        for _ in 0..<6 {
            await service.refresh()
        }
        #expect(reads.value == baseline)
        #expect(await recorder.count("deliver") == count)
        try await receive(message("/status", id: "om_status", reply: request.sourceID), service: service, recorder: recorder)
        #expect(reads.value == baseline + 1)
        #expect(await recorder.last("deliver")?.text?.contains("manually queryable") == true)
        // The first creation is still unknown, including across a Host restart.
        await service.shutdown()
        if expireAtStartup {
            time.withValue { $0 = $0.addingTimeInterval(9 * 86_400) }
        }
        let reopened = await self.service(f, host: host, recorder: recorder, secrets: secrets, now: { time.value }, onRead: { reads.withValue { $0 += 1 } })
        await reopened.start()
        try await connected(reopened, recorder: recorder)
        if !expireAtStartup {
            #expect(reopened.state.requests.contains { $0.id == request.id })
            time.withValue { $0 = $0.addingTimeInterval(9 * 86_400) }
        }
        let beforeExpiry = reads.value, sends = await recorder.count("deliver")
        for _ in 0..<6 {
            await reopened.refresh()
        }
        #expect(reads.value == beforeExpiry)
        #expect(await recorder.count("deliver") == sends)
        #expect(reopened.state.requests.isEmpty)
        let persisted = FeishuStore(file: f.root.appendingPathComponent("feishu.json"))
        for _ in 0..<200 {
            if try await persisted.load().requests.isEmpty {
                break
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(try await persisted.load().requests.isEmpty)
        #expect(try await f.interaction.store.message(request.id)?.answer == "manually queryable")
        await reopened.shutdown()
        try await f.cleanup()
    }

    @Test
    func retentionKeepsAnActiveRequestWithAKnownCard() async throws {
        let f = try await AgentInteractionTestSupport(), recorder = FeishuRecorder(), time = LockIsolated(Date()), reads = LockIsolated(0)
        let main = await f.orbie()
        try await main.create(pluginID: "codex", providerID: nil)
        let host = host(f, main), service = await service(f, host: host, recorder: recorder, secrets: .inMemory(), now: { time.value }, onRead: { reads.withValue { $0 += 1 } })
        try await bind(service, recorder: recorder)
        try await receive(message("still working"), service: service, recorder: recorder)
        try await acknowledge(service, recorder: recorder)
        let request = try #require(service.state.requests.first), baseline = reads.value
        time.withValue { $0 = $0.addingTimeInterval(9 * 86_400) }
        await service.refresh()
        #expect(service.state.requests.contains { $0.id == request.id })
        #expect(reads.value == baseline + 1 && f.writes.count == 1)
        await service.shutdown()
        try await f.cleanup()
    }

    @Test(arguments: [false, true], [false, true])
    func finalReplyWaitsForReconnect(processExit: Bool, completeWhileOffline: Bool) async throws {
        let f = try await AgentInteractionTestSupport(), recorder = FeishuRecorder(), reads = LockIsolated(0)
        let main = await f.orbie()
        try await main.create(pluginID: "codex", providerID: nil)
        let host = host(f, main)
        let store = await f.interaction.store
        let service = await service(f, host: host, recorder: recorder, secrets: .inMemory(), onRead: { reads.withValue { $0 += 1 } }, changes: {
            if completeWhileOffline {
                return await store.changes()
            }
            return AsyncStream { $0.finish() }
        })
        try await bind(service, recorder: recorder)
        try await receive(message("request"), service: service, recorder: recorder)
        try await acknowledge(service, recorder: recorder)
        let request = try #require(service.state.requests.first), original = try #require(try await f.interaction.store.message(request.id))
        let oldConnection = try #require(await recorder.last("connect"))
        let sent = await recorder.count("deliver"), attempts = await recorder.deliveryAttempts
        if processExit {
            await recorder.exit()
            try await disconnected(service)
        } else {
            await service.receive(.init(version: 1, type: "connection", generation: oldConnection.generation, status: "reconnecting"))
        }
        let baseline = reads.value
        if completeWhileOffline {
            try await f.complete(original, answer: "finished during outage")
            await main.refresh()
        }
        for _ in 0..<3 {
            await service.refresh()
        }
        #expect(reads.value == baseline)
        #expect(await recorder.deliveryAttempts == attempts)
        #expect(service.state.requests.first?.deliveryUnknown == false)
        if processExit {
            _ = try await restarted(after: oldConnection.generation, recorder: recorder)
            await service.receive(.init(version: 1, type: "connection", generation: oldConnection.generation, status: "connected"))
            await service.refresh()
            #expect(await recorder.deliveryAttempts == attempts)
        }
        try await connected(service, recorder: recorder)
        if !completeWhileOffline {
            try await f.complete(original, answer: "finished after reconnect")
            await main.refresh()
        }
        await service.refresh()
        let final = try #require(await recorder.last("deliver"))
        #expect(await recorder.count("deliver") == sent + 1)
        #expect(final.cardID == "om_card" && final.final == true)
        #expect(final.text?.contains(completeWhileOffline ? "finished during outage" : "finished after reconnect") == true)
        try await acknowledge(service, recorder: recorder)
        for _ in 0..<3 {
            await service.refresh()
        }
        #expect(await recorder.count("deliver") == sent + 1)
        #expect(service.state.requests.first?.terminal == true && f.writes.count == 1)
        await service.shutdown()
        try await f.cleanup()
    }

    @Test
    func hostRestartAndFailedInitialConnectionDoNotConsumeTheFinalDelivery() async throws {
        let f = try await AgentInteractionTestSupport(), recorder = FeishuRecorder()
        let main = await f.orbie()
        try await main.create(pluginID: "codex", providerID: nil)
        let host = host(f, main), secrets = SecretsService.inMemory()
        let service = await service(f, host: host, recorder: recorder, secrets: secrets)
        try await bind(service, recorder: recorder)
        try await receive(message("request"), service: service, recorder: recorder)
        try await acknowledge(service, recorder: recorder)
        let request = try #require(service.state.requests.first)
        await service.shutdown()
        try await f.complete(#require(try await f.interaction.store.message(request.id)), answer: "finished offline")
        await main.refresh()
        let count = await recorder.count("deliver"), attempts = await recorder.deliveryAttempts
        let reopened = await self.service(f, host: host, recorder: recorder, secrets: secrets)
        await reopened.start()
        let failedConnection = try #require(await recorder.last("connect"))
        await reopened.refresh()
        #expect(await recorder.deliveryAttempts == attempts)
        #expect(reopened.state.requests.first?.deliveryUnknown == false)
        await recorder.exit()
        try await disconnected(reopened)
        _ = try await restarted(after: failedConnection.generation, recorder: recorder)
        await reopened.refresh()
        #expect(await recorder.deliveryAttempts == attempts)
        try await connected(reopened, recorder: recorder)
        await reopened.refresh()
        let final = try #require(await recorder.last("deliver"))
        #expect(await recorder.count("deliver") == count + 1)
        #expect(final.cardID == "om_card" && final.final == true && final.text?.contains("finished offline") == true)
        try await acknowledge(reopened, recorder: recorder)
        #expect(reopened.state.requests.first?.terminal == true && f.writes.count == 1)
        await reopened.shutdown()
        try await f.cleanup()
    }

    @Test(arguments: [FeishuError.notWritten, .transport])
    func onlyProvenUnwrittenCommandsMayRetryAfterSendThrows(error: FeishuError) async throws {
        let f = try await AgentInteractionTestSupport(), recorder = FeishuRecorder()
        let main = await f.orbie()
        try await main.create(pluginID: "codex", providerID: nil)
        let host = host(f, main), secrets = SecretsService.inMemory()
        let service = await service(f, host: host, recorder: recorder, secrets: secrets)
        try await bind(service, recorder: recorder)
        try await receive(message("request"), service: service, recorder: recorder)
        try await acknowledge(service, recorder: recorder)
        let request = try #require(service.state.requests.first)
        try await f.complete(#require(try await f.interaction.store.message(request.id)), answer: "final reply")
        await main.refresh()
        let count = await recorder.count("deliver")
        await recorder.failNextDelivery(error)
        await service.refresh()
        #expect(service.state.requests.first?.deliveryUnknown == (error != .notWritten))
        let attempts = await recorder.deliveryAttempts
        for _ in 0..<3 {
            await service.refresh()
        }
        #expect(await recorder.deliveryAttempts == attempts)
        await service.shutdown()
        let reopened = await self.service(f, host: host, recorder: recorder, secrets: secrets)
        await reopened.start()
        try await connected(reopened, recorder: recorder)
        await reopened.refresh()
        #expect(await recorder.count("deliver") == count + (error == .notWritten ? 1 : 0))
        if error == .notWritten {
            let final = try #require(await recorder.last("deliver"))
            #expect(final.cardID == "om_card" && final.final == true && final.text?.contains("final reply") == true)
            try await acknowledge(reopened, recorder: recorder)
            #expect(reopened.state.requests.first?.terminal == true)
        }
        #expect(f.writes.count == 1)
        await reopened.shutdown()
        try await f.cleanup()
    }

    @Test
    func absentChannelProcessProvesNoCommandWasWritten() async {
        let process = FeishuChannelProcess(), command = FeishuCommand(type: "deliver", generation: UUID())
        await #expect(throws: FeishuError.notWritten) { try await process.send(command) }
        await process.stop()
        await #expect(throws: FeishuError.notWritten) { try await process.send(command) }
    }

    @Test
    func progressCoalescesAndFinalTimingSurvivesQueriesAndRestart() async throws {
        let f = try await AgentInteractionTestSupport(), recorder = FeishuRecorder(), time = LockIsolated(Date())
        let main = await f.orbie()
        try await main.create(pluginID: "codex", providerID: nil)
        let host = host(f, main), secrets = SecretsService.inMemory()
        let service = await service(f, host: host, recorder: recorder, secrets: secrets, now: { time.value })
        try await bind(service, recorder: recorder)
        try await receive(message("request"), service: service, recorder: recorder)
        try await acknowledge(service, recorder: recorder)
        let request = try #require(service.state.requests.first), initial = await recorder.count("deliver")
        #expect(await recorder.last("deliver")?.text?.contains("已用时 0 秒") == true)
        try await f.interaction.store.update(request.id) { $0.status = .running }
        time.setValue(request.received.addingTimeInterval(2))
        await service.refresh()
        #expect(await recorder.count("deliver") == initial)
        time.setValue(request.received.addingTimeInterval(3))
        await service.refresh()
        #expect(await recorder.count("deliver") == initial + 1)
        #expect(await recorder.last("deliver")?.text?.contains("Orbie 处理中\n已用时 3 秒") == true)
        // Changes while the card update is in flight are rendered from the latest state.
        try await f.interaction.store.update(request.id) { $0.status = .uncertain }
        time.setValue(request.received.addingTimeInterval(4))
        await service.refresh()
        #expect(await recorder.count("deliver") == initial + 1)
        try await acknowledge(service, recorder: recorder)
        await service.refresh()
        #expect(await recorder.count("deliver") == initial + 1)
        time.setValue(request.received.addingTimeInterval(6))
        await service.refresh()
        #expect(await recorder.count("deliver") == initial + 2)
        #expect(await recorder.last("deliver")?.text?.contains("结果未确认，请在 CtrlX 查看\n已用时 6 秒") == true)
        try await acknowledge(service, recorder: recorder)
        time.setValue(request.received.addingTimeInterval(20))
        await service.refresh()
        #expect(await recorder.count("deliver") == initial + 2)
        time.setValue(request.received.addingTimeInterval(21))
        await service.refresh()
        #expect(await recorder.count("deliver") == initial + 3)
        #expect(await recorder.last("deliver")?.text?.contains("已用时 21 秒") == true)
        try await acknowledge(service, recorder: recorder)
        time.setValue(request.received.addingTimeInterval(22))
        try await f.complete(#require(try await f.interaction.store.message(request.id)), answer: "done")
        await main.refresh()
        await service.refresh()
        let final = try #require(await recorder.last("deliver"))
        #expect(await recorder.count("deliver") == initial + 4)
        #expect(final.final == true && final.text?.contains("等待耗时 22 秒") == true)
        try await acknowledge(service, recorder: recorder)
        await service.shutdown()
        time.setValue(request.received.addingTimeInterval(3_600))
        let reopened = await self.service(f, host: host, recorder: recorder, secrets: secrets, now: { time.value })
        await reopened.start()
        try await connected(reopened, recorder: recorder)
        #expect(await recorder.count("deliver") == initial + 4)
        try await receive(message("/status", id: "om_status", reply: request.sourceID), service: reopened, recorder: recorder)
        #expect(await recorder.last("deliver")?.text == final.text)
        #expect(reopened.state.requests.first?.observedCompletionAt == request.received.addingTimeInterval(22))
        #expect(f.writes.count == 1)
        await reopened.shutdown()
        try await f.cleanup()
    }

    @Test(arguments: [false, true])
    func elapsedOnlyUpdatesRespectRestartAndTextFallback(textOnly: Bool) async throws {
        let f = try await AgentInteractionTestSupport(), recorder = FeishuRecorder(), time = LockIsolated(Date())
        let main = await f.orbie()
        try await main.create(pluginID: "codex", providerID: nil)
        let host = host(f, main), secrets = SecretsService.inMemory()
        let service = await service(f, host: host, recorder: recorder, secrets: secrets, now: { time.value })
        try await bind(service, recorder: recorder)
        try await receive(message("request"), service: service, recorder: recorder)
        try await acknowledge(service, recorder: recorder, textOnly: textOnly)
        let request = try #require(service.state.requests.first), initial = await recorder.count("deliver")
        let sentAt = try #require(request.lastProgressAt)
        time.setValue(sentAt.addingTimeInterval(14))
        await service.refresh()
        #expect(await recorder.count("deliver") == initial)
        await service.shutdown()
        let reopened = await self.service(f, host: host, recorder: recorder, secrets: secrets, now: { time.value })
        await reopened.start()
        try await connected(reopened, recorder: recorder)
        #expect(await recorder.count("deliver") == initial)
        time.setValue(sentAt.addingTimeInterval(15))
        await reopened.refresh()
        #expect(await recorder.count("deliver") == initial + (textOnly ? 0 : 1))
        if !textOnly {
            let progress = try #require(await recorder.last("deliver"))
            #expect(progress.cardID == "om_card" && progress.final == false)
            #expect(progress.text?.contains("已用时") == true)
            try await acknowledge(reopened, recorder: recorder)
        }
        time.setValue(sentAt.addingTimeInterval(16))
        await reopened.refresh()
        #expect(await recorder.count("deliver") == initial + (textOnly ? 0 : 1))
        #expect(f.writes.count == 1)
        await reopened.shutdown()
        try await f.cleanup()
    }

    @Test(arguments: [(-5.0, "0 秒"), (59, "59 秒"), (60, "1 分 0 秒"), (3_661, "1 小时 1 分 1 秒")])
    func elapsedFormattingKeepsTheHeaderAndOldMappings(sample: (TimeInterval, String)) throws {
        let start = Date(timeIntervalSince1970: 100)
        var request = FeishuRequest(sourceID: "om_request", senderID: "ou_owner", digest: "digest", received: start)
        request.timingStartedAt = start
        let pane = WorkspacePaneIdentity(serverID: "test", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        request.instance = .init(hostID: UUID(), pluginID: "codex", processID: 1, processRuntimeID: "test", workspacePane: pane, paneID: "%1", conversationID: "test", displayName: "Orbie", workingDirectory: "/test", capabilities: nil, readiness: .ready)
        let running = FeishuReply(text: "处理中\n\n正文", terminal: false)
        #expect(running.displayText(for: request, at: start.addingTimeInterval(sample.0)) == "处理中\n已用时 \(sample.1)\n\n正文")
        let final = FeishuReply(text: "已回复\n\n" + String(repeating: "x", count: 25_000), terminal: true)
        request.observedCompletionAt = start.addingTimeInterval(sample.0)
        let rendered = final.displayText(for: request, at: start.addingTimeInterval(86_400))
        #expect(rendered.hasPrefix("已回复\n等待耗时 \(sample.1)\n\n"))
        let preview = FeishuService.preview(rendered)
        #expect(preview.contains("等待耗时 \(sample.1)") && preview.utf8.count <= 20_000)
        request.observedCompletionAt = nil
        request.timingStartedAt = nil
        request.terminal = true
        let old = try JSONDecoder().decode(FeishuRequest.self, from: JSONEncoder().encode(request))
        #expect(old.timingStartedAt == nil && old.lastProgressAt == nil && old.observedCompletionAt == nil)
        #expect(final.displayText(for: old, at: start.addingTimeInterval(86_400)) == final.text)
        request.instance = nil
        #expect(running.displayText(for: request, at: start) == running.text)
    }

    @Test(arguments: ["lostReceipt", "rateLimited"])
    func legacyFinishedRequestsDoNotAcquireTimingOnRetryOrQuery(outcome: String) async throws {
        let f = try await AgentInteractionTestSupport(), recorder = FeishuRecorder(), time = LockIsolated(Date())
        let main = await f.orbie()
        try await main.create(pluginID: "codex", providerID: nil)
        let host = host(f, main), secrets = SecretsService.inMemory()
        let service = await service(f, host: host, recorder: recorder, secrets: secrets, now: { time.value })
        try await bind(service, recorder: recorder)
        try await receive(message("request"), service: service, recorder: recorder)
        try await acknowledge(service, recorder: recorder)
        let request = try #require(service.state.requests.first)
        time.setValue(request.received.addingTimeInterval(6))
        try await f.complete(#require(try await f.interaction.store.message(request.id)), answer: "finished at six seconds")
        await main.refresh()
        await service.refresh()
        let final = try #require(await recorder.last("deliver"))
        if outcome == "rateLimited" {
            await service.receive(.init(version: 1, type: "deliveryResult", generation: final.generation, status: "rate_limited", deliveryID: final.deliveryID, revision: final.revision, deliveryKind: .cardUpdate, retryAfter: 30))
        }
        #expect(service.state.requests.first?.terminal == false)
        await service.shutdown()
        try await removeTimingMetadata(f)
        time.setValue(request.received.addingTimeInterval(86_400))
        let count = await recorder.count("deliver")
        let reopened = await self.service(f, host: host, recorder: recorder, secrets: secrets, now: { time.value })
        await reopened.start()
        try await connected(reopened, recorder: recorder)
        #expect(await recorder.count("deliver") == count + (outcome == "rateLimited" ? 1 : 0))
        if outcome == "rateLimited" {
            #expect(await recorder.last("deliver")?.text?.contains("等待耗时") == false)
            try await acknowledge(reopened, recorder: recorder)
        }
        try await receive(message("/status", id: "om_status", reply: request.sourceID), service: reopened, recorder: recorder)
        let query = try #require(await recorder.last("deliver")?.text)
        #expect(query.contains("finished at six seconds") && !query.contains("耗时") && !query.contains("已用时"))
        #expect(reopened.state.requests.first?.timingStartedAt == nil)
        #expect(reopened.state.requests.first?.observedCompletionAt == nil && f.writes.count == 1)
        await reopened.shutdown()
        try await f.cleanup()
    }

    @Test
    func legacyActiveRequestsKeepTimingDisabledAfterNewProgressWrites() async throws {
        let f = try await AgentInteractionTestSupport(), recorder = FeishuRecorder(), time = LockIsolated(Date())
        let main = await f.orbie()
        try await main.create(pluginID: "codex", providerID: nil)
        let host = host(f, main), secrets = SecretsService.inMemory()
        let service = await service(f, host: host, recorder: recorder, secrets: secrets, now: { time.value })
        try await bind(service, recorder: recorder)
        try await receive(message("request"), service: service, recorder: recorder)
        try await acknowledge(service, recorder: recorder)
        let request = try #require(service.state.requests.first), count = await recorder.count("deliver")
        await service.shutdown()
        try await removeTimingMetadata(f)
        time.setValue(request.received.addingTimeInterval(60))
        let reopened = await self.service(f, host: host, recorder: recorder, secrets: secrets, now: { time.value })
        await reopened.start()
        try await connected(reopened, recorder: recorder)
        #expect(await recorder.count("deliver") == count)
        try await f.interaction.store.update(request.id) { $0.status = .running }
        await reopened.refresh()
        #expect(await recorder.last("deliver")?.text == "Orbie 处理中")
        #expect(reopened.state.requests.first?.lastProgressAt == time.value)
        try await acknowledge(reopened, recorder: recorder)
        time.setValue(request.received.addingTimeInterval(61))
        try await f.complete(#require(try await f.interaction.store.message(request.id)), answer: "legacy result")
        await main.refresh()
        await reopened.refresh()
        #expect(await recorder.last("deliver")?.text == "Orbie 已回复\n\nlegacy result")
        #expect(reopened.state.requests.first?.timingStartedAt == nil && reopened.state.requests.first?.observedCompletionAt == nil)
        #expect(f.writes.count == 1)
        await reopened.shutdown()
        try await f.cleanup()
    }

    @Test(arguments: [false, true], [false, true])
    func clockRollbackResetsProgressWithoutBlockingApproval(restart: Bool, approval: Bool) async throws {
        let f = try await AgentInteractionTestSupport(), recorder = FeishuRecorder(), time = LockIsolated(Date())
        let main = await f.orbie()
        try await main.create(pluginID: "codex", providerID: nil)
        let host = host(f, main), secrets = SecretsService.inMemory()
        let service = await service(f, host: host, recorder: recorder, secrets: secrets, now: { time.value })
        try await bind(service, recorder: recorder)
        try await receive(message("request"), service: service, recorder: recorder)
        try await acknowledge(service, recorder: recorder)
        let request = try #require(service.state.requests.first)
        try await f.interaction.store.update(request.id) { $0.status = .running }
        time.setValue(request.received.addingTimeInterval(10))
        await service.refresh()
        try await acknowledge(service, recorder: recorder)
        let count = await recorder.count("deliver")
        time.withValue { $0 = $0.addingTimeInterval(-600) }
        if approval {
            f.observations[0].readiness = .awaitingHuman
            await main.refresh()
            #expect(main.instance?.readiness == .awaitingHuman)
        }
        let current: FeishuService
        if restart {
            await service.shutdown()
            current = await self.service(f, host: host, recorder: recorder, secrets: secrets, now: { time.value })
            await current.start()
            try await connected(current, recorder: recorder)
        } else {
            current = service
        }
        await current.refresh()
        #expect(await recorder.count("deliver") == count + 1)
        let updated = try #require(await recorder.last("deliver")?.text)
        #expect(updated.contains(approval ? "需要你在 CtrlX 中回答或审批" : "Orbie 处理中"))
        #expect(updated.contains("已用时 0 秒") && current.state.requests.first?.lastProgressAt == time.value)
        try await acknowledge(current, recorder: recorder)
        if approval {
            f.observations[0].readiness = .ready
            await main.refresh()
        }
        let anchor = time.value, interval: TimeInterval = approval ? 3 : 15
        time.setValue(anchor.addingTimeInterval(interval - 1))
        await current.refresh()
        #expect(await recorder.count("deliver") == count + 1)
        time.setValue(anchor.addingTimeInterval(interval))
        await current.refresh()
        #expect(await recorder.count("deliver") == count + 2)
        try await acknowledge(current, recorder: recorder)
        time.withValue { $0 = $0.addingTimeInterval(1) }
        try await f.complete(#require(try await f.interaction.store.message(request.id)), answer: "done")
        await main.refresh()
        await current.refresh()
        #expect(await recorder.count("deliver") == count + 3)
        #expect(await recorder.last("deliver")?.final == true && f.writes.count == 1)
        await current.shutdown()
        try await f.cleanup()
    }

    @Test
    func clockRollbackDoesNotReleaseServerBackoff() async throws {
        let f = try await AgentInteractionTestSupport(), recorder = FeishuRecorder(), time = LockIsolated(Date())
        let main = await f.orbie()
        try await main.create(pluginID: "codex", providerID: nil)
        let host = host(f, main), service = await service(f, host: host, recorder: recorder, secrets: .inMemory(), now: { time.value })
        try await bind(service, recorder: recorder)
        try await receive(message("request"), service: service, recorder: recorder)
        try await acknowledge(service, recorder: recorder)
        let sentAt = try #require(service.state.requests.first?.lastProgressAt)
        time.setValue(sentAt.addingTimeInterval(15))
        await service.refresh()
        let progress = try #require(await recorder.last("deliver")), count = await recorder.count("deliver")
        await service.receive(.init(version: 1, type: "deliveryResult", generation: progress.generation, status: "rate_limited", deliveryID: progress.deliveryID, revision: progress.revision, deliveryKind: .cardUpdate, retryAfter: 30))
        let deadline = try #require(service.state.requests.first?.nextAttemptAt)
        time.withValue { $0 = $0.addingTimeInterval(-600) }
        for _ in 0..<3 {
            await service.refresh()
        }
        #expect(await recorder.count("deliver") == count)
        #expect(service.state.requests.first?.nextAttemptAt == deadline)
        time.setValue(deadline)
        await service.refresh()
        #expect(await recorder.count("deliver") == count + 1 && f.writes.count == 1)
        await service.shutdown()
        try await f.cleanup()
    }

    @Test(arguments: ["a", "中", "👩🏽‍💻", "e\u{301}"])
    func previewIncludesItsFooterWithinOneSDKChunk(character: String) {
        let short = String(repeating: character, count: 10)
        #expect(FeishuService.preview(short) == short)
        let long = String(repeating: character, count: 25_000)
        let preview = FeishuService.preview(long)
        #expect(preview.hasSuffix("（内容已截断，请在 CtrlX 查看完整回复。）"))
        #expect(preview.utf8.count <= 20_000 && preview.utf16.count <= 20_000)
        #expect(preview.count < long.count)
        #expect(FeishuService.preview(String(repeating: "x", count: 20_000)).count == 20_000)
    }
}
