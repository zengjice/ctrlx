import ConcurrencyExtras
import CtrlxCommon
import CtrlxEncryption
import CtrlxNetworking
import Dependencies
import Foundation
import Testing
@testable import CtrlxServerFeature

@MainActor
struct OrbieChatHostTests {
    private func coordinator(_ fixture: AgentInteractionTestSupport, service: OrbieService) -> AppCoordinator {
        withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
        } operation: {
            let coordinator = AppCoordinator()
            coordinator.agentRuntimeCatalog = fixture.catalog
            coordinator.agentMessages = fixture.interaction
            coordinator.orbie = service
            return coordinator
        }
    }

    @Test
    func remoteBotRequiresConfirmationAndVerifiesItsFirstDelivery() async throws {
        let f = try await AgentInteractionTestSupport()
        let service = await f.orbie()
        try await service.create(pluginID: "codex", providerID: "inherited")
        let host = coordinator(f, service: service)
        host.orbiters = await f.orbiters()
        let client = host.localBotEndpoint
        let info = try await client.request(.orbiterDirectory(offset: 0), hostID: f.hostID)
        #expect(info.directory?.providerID == "inherited")
        let id = UUID()
        try await service.send(text: "Track the releases", id: id)
        let message = try #require(try await f.interaction.store.message(id))
        try await f.complete(message, answer: "Confirmed sources\n" + OrbiterSuggestion.format)
        let preview = try await client.request(.orbiterDraft(conversationID: "orbie", messageID: id), hostID: f.hostID)
        let draft = try #require(preview.bot)
        #expect(host.orbiters?.contacts.isEmpty == true && draft.sourceMessageID == id)
        await #expect(throws: AgentWorkflowError.self) { try await client.request(.saveBot(draft)) }
        for _ in 1...2 {
            let saved = try await client.request(.saveBot(draft), hostID: f.hostID)
            #expect(saved.createdConversationID == draft.conversationID)
        }
        #expect(host.orbiters?.contacts.count == 1 && f.launches.count == 1)
        let page = try await client.request(.snapshot(conversationID: draft.conversationID, endingAt: nil), hostID: f.hostID)
        let state = try #require(page.snapshot)
        #expect(state.botVersion == 1 && state.instance == nil && state.availability == nil)
        let ready = try await client.prepareToSend(state)
        let preferences = PreferencesService.inMemory()
        let drafts = OrbieChatDrafts(preferences: preferences)
        drafts.setText("Update", host: "viewer", conversation: state.conversationID)
        _ = try drafts.beginSend(host: "viewer", snapshot: ready)
        var edited = try #require(host.orbiters?.contacts.first?.bot)
        edited.instructions = "Only track production releases"
        let updated = try await client.request(.saveBot(edited), hostID: f.hostID)
        let attempt = try #require(OrbieChatDrafts(preferences: preferences).draft(host: "viewer", conversation: state.conversationID).attempt)
        #expect(attempt.botRevision == 1 && updated.bot?.revision == 2)
        let request = ManageOrbieChat.Operation.send(conversationID: state.conversationID, id: attempt.id, text: attempt.text)
        for revision in [nil, attempt.botRevision] {
            await #expect(throws: AgentWorkflowError.self) {
                try await client.request(request, hostID: state.hostID, instance: attempt.instance, botRevision: revision)
            }
        }
        #expect(f.writes.count == 1 && host.orbiters?.contacts.first?.messageIDs.isEmpty == true)
        let fresh = try await client.request(.snapshot(conversationID: state.conversationID, endingAt: nil), hostID: f.hostID)
        let current = try #require(fresh.snapshot)
        for _ in 1...2 {
            let receipt = try await client.request(request, hostID: state.hostID, instance: current.instance, botRevision: current.botRevision)
            #expect(receipt.acceptedMessageFailed == false && f.writes.count == 2)
        }
        try await f.cleanup()
    }

    @Test
    func scheduledFailureOpensTheBotWithoutLaunchingATab() async throws {
        let f = try await AgentInteractionTestSupport()
        let host = await coordinator(f, service: f.orbie())
        let orbiters = await f.orbiters()
        host.orbiters = orbiters
        var bot = OrbiterBot()
        bot.name = "Watcher"
        bot.instructions = "Check releases"
        let saved = try await orbiters.saveBot(bot)
        host.orbiePanel.start { }
        defer { host.orbiePanel.stop() }
        host.openAgentNotification(nil, pairID: nil, orbiter: .init(hostID: f.hostID, botID: bot.id))
        #expect(host.orbiePanel.selectedAgentID == saved.id && f.launches.isEmpty)
        try await f.cleanup()
    }

    @Test
    func remoteSendAndRetryWriteOnceWithoutConsumingMacDraft() async throws {
        let f = try await AgentInteractionTestSupport()
        let service = await f.orbie()
        try await service.create(pluginID: "codex", providerID: nil)
        service.draft = "same text"
        await service.saveDraft()
        let host = coordinator(f, service: service), id = UUID(), instance = try #require(service.instance)
        let request = ManageOrbieChat(.send(conversationID: "orbie", id: id, text: "same text"), expectedHostID: f.hostID, expectedCreationID: service.record?.creation?.id, expectedInstance: instance)
        let sent = try await host.handleOrbieChat(request)
        #expect(sent.acceptedMessageID == id && sent.acceptedMessageFailed == false)
        #expect(service.draft == "same text" && f.writes.count == 1)
        let retry = try await host.handleOrbieChat(request)
        #expect(retry.acceptedMessageID == id && f.writes.count == 1)
        #expect(f.writes == ["same text\n\n[CtrlX message: \(id.uuidString)]"])
        let message = try #require(try await f.interaction.store.message(id))
        try await f.complete(message)
        await service.refresh()
        #expect(service.draft == "same text")
        let reopened = await f.orbie()
        #expect(reopened.draft == "same text")
        let receipt = try await host.handleOrbieChat(.init(.receipt(conversationID: "orbie", id: id), expectedHostID: f.hostID))
        #expect(receipt.acceptedMessageID == id)
        try await f.cleanup()
    }

    @Test
    func staleHostBindingAndConversationCannotWrite() async throws {
        let f = try await AgentInteractionTestSupport()
        let service = await f.orbie()
        try await service.create(pluginID: "codex", providerID: nil)
        let host = coordinator(f, service: service), bound = try #require(service.instance), creation = service.record?.creation?.id
        await #expect(throws: AgentWorkflowError.self) {
            try await host.handleOrbieChat(.init(.setEnabled(false)))
        }
        await #expect(throws: AgentWorkflowError.self) {
            try await host.handleOrbieChat(.init(.reset, expectedHostID: UUID(), expectedCreationID: creation))
        }
        await #expect(throws: AgentWorkflowError.self) {
            try await host.handleOrbieChat(.init(.send(conversationID: "orbie", id: UUID(), text: "wrong binding"), expectedHostID: f.hostID, expectedCreationID: UUID(), expectedInstance: bound))
        }
        f.observations[0].conversationID = "replacement"
        await #expect(throws: AgentWorkflowError.self) {
            try await host.handleOrbieChat(.init(.send(conversationID: "orbie", id: UUID(), text: "stale"), expectedHostID: f.hostID, expectedCreationID: creation, expectedInstance: bound))
        }
        #expect(f.writes.isEmpty && service.record?.enabled == true)
        try await f.cleanup()
    }

    @Test
    func snapshotPagingDoesNotMoveMacHistoryOrExposeAnotherConversation() async throws {
        let f = try await AgentInteractionTestSupport()
        let service = await f.orbie()
        try await service.create(pluginID: "codex", providerID: nil)
        for i in 0..<7 {
            service.draft = "message \(i)"
            await service.send()
            try await f.complete(#require(service.messages.last))
            await service.refresh()
        }
        let ids = try #require(service.record?.messageIDs)
        await service.loadHistory(endingAt: ids[1])
        let macPage = service.messages
        let macHistory = service.historyPage.messages
        service.draft = "Mac-only draft"
        let host = coordinator(f, service: service)
        let latest = try #require(try await host.handleOrbieChat(.init(.snapshot(conversationID: "orbie", endingAt: nil))).snapshot)
        #expect(latest.messages.map(\.id) == Array(ids.suffix(3)))
        let older = try #require(try await host.handleOrbieChat(.init(.snapshot(conversationID: "orbie", endingAt: latest.olderPageEndID), expectedHostID: f.hostID)).snapshot)
        #expect(older.messages.count == 3 && older.messages.last?.id == ids[3])
        #expect(service.messages == macPage && service.draft == "Mac-only draft")
        #expect(service.historyPage.messages == macHistory)
        await #expect(throws: AgentWorkflowError.self) {
            try await host.handleOrbieChat(.init(.attachments(conversationID: "orbie", messageID: UUID()), expectedHostID: f.hostID))
        }
        await #expect(throws: AgentWorkflowError.self) {
            try await host.handleOrbieChat(.init(.receipt(conversationID: "missing", id: ids[0]), expectedHostID: f.hostID))
        }
        try await f.cleanup()
    }

    @Test
    func orbiterSendAndCreationPreserveMacDraftsAndRejectReusedMessageID() async throws {
        let f = try await AgentInteractionTestSupport()
        let service = await f.orbie(), orbiters = await f.orbiters()
        orbiters.draft = .init(title: "Mac draft", goal: "Keep this", directory: f.root.path)
        let host = coordinator(f, service: service)
        host.orbiters = orbiters
        var draft = OrbieChatOrbiterDraft()
        draft.title = "iOS Orbiter"
        draft.goal = "iOS initial text"
        draft.directory = f.root.path
        let result = try await host.handleOrbieChat(.init(.createOrbiter(draft, pluginID: "codex", providerID: nil, forkSource: nil), expectedHostID: f.hostID))
        let id = try #require(result.createdConversationID), bound = try #require(result.snapshot?.instance)
        #expect(orbiters.draft.title == "Mac draft" && orbiters.draft.goal == "Keep this")
        orbiters.drafts[id] = "Mac conversation draft"
        let messageID = UUID()
        let send = ManageOrbieChat(.send(conversationID: id, id: messageID, text: "iOS message"), expectedHostID: f.hostID, expectedInstance: bound)
        _ = try await host.handleOrbieChat(send)
        _ = try await host.handleOrbieChat(send)
        #expect(f.writes.count == 1 && orbiters.drafts[id] == "Mac conversation draft")
        await #expect(throws: AgentWorkflowError.self) {
            try await host.handleOrbieChat(.init(.send(conversationID: id, id: messageID, text: "different text"), expectedHostID: f.hostID, expectedInstance: bound))
        }
        #expect(f.writes.count == 1)
        try await f.cleanup()
    }

    @Test
    func fileSourcesRequireTheReplysOriginalConversationAndWorkspace() async throws {
        let f = try await AgentInteractionTestSupport()
        let service = await f.orbie()
        try await service.create(pluginID: "codex", providerID: nil)
        service.draft = "Make a chart"
        await service.send()
        let message = try #require(service.messages.last), instance = try #require(service.instance)
        try await f.complete(message, answer: "<repo:chart.svg>")
        await service.refresh()
        let host = coordinator(f, service: service)
        var pane = PaneState(paneId: instance.paneID, currentPath: instance.workingDirectory, agentSession: .init(paneId: instance.paneID, pluginID: instance.pluginID))
        pane.workspaceIdentity = instance.workspacePane
        pane.claudeSessionID = instance.conversationID
        pane.agentSession?.detectedProjectPath = instance.workingDirectory
        host.windowManager.setPaneStatesForPreview([pane])
        let request = ManageOrbieChat(.fileSource(conversationID: "orbie", messageID: message.id), expectedHostID: f.hostID)
        let result = try await host.handleOrbieChat(request)
        #expect(result.fileSource?.context.projectDirectory == instance.workingDirectory)
        #expect(result.fileSource?.messageID == message.id)
        f.observations[0].conversationID = "replacement"
        await service.refresh()
        pane.claudeSessionID = "replacement"
        host.windowManager.setPaneStatesForPreview([pane])
        await #expect(throws: AgentWorkflowError.self) { try await host.handleOrbieChat(request) }
        try await f.cleanup()
    }

    @Test(arguments: [300, 400, 512])
    func largePagesFitRelayFramesAndCanBeReadInBothDirections(kib: Int) async throws {
        let f = try await AgentInteractionTestSupport()
        let original = await f.orbie()
        try await original.create(pluginID: "codex", providerID: nil)
        let instance = try #require(original.instance)
        var record = try #require(original.record)
        for i in 0..<5 {
            var message = AgentMessage(instance: instance, text: "Message \(i)")
            message.status = .succeeded
            message.answer = String(repeating: "x", count: kib * 1_024)
            try await f.interaction.store.insert(message)
            record.messageIDs.append(message.id)
        }
        try await OrbieStore(paths: f.paths, hostID: f.hostID).save(record)
        let service = await f.orbie(), host = coordinator(f, service: service)
        let key = "sender/key/with/slashes", commandID = UUID()
        func read(_ operation: ManageOrbieChat.Operation) async throws -> OrbieChatSnapshot {
            let response = try await host.handleOrbieChat(.init(operation, expectedHostID: f.hostID), commandID: commandID, senderKeyID: key)
            let frame = try RelayPayloadLimits.encryptedFrameBytes(.commandResponse(.init(commandId: commandID, success: true, orbieChat: response)), senderKeyID: key)
            #expect(frame <= RelayPayloadLimits.maxWebSocketFrameBytes)
            let page = try #require(response.snapshot)
            #expect(!page.messages.isEmpty)
            #expect(page.messages.allSatisfy { $0.answer?.utf8.count == kib * 1_024 })
            return page
        }
        var seen: [UUID] = [], end: UUID?
        for _ in 0..<6 {
            let page = try await read(.snapshot(conversationID: "orbie", endingAt: end))
            seen = page.messages.map(\.id) + seen
            guard let older = page.olderPageEndID else { break }
            end = older
        }
        #expect(seen == record.messageIDs)
        seen = []
        var start = try #require(record.messageIDs.first)
        for _ in 0..<6 {
            let page = try await read(.snapshotForward(conversationID: "orbie", startingAt: start))
            seen += page.messages.map(\.id)
            guard let newer = page.newerPageStartID else { break }
            start = newer
        }
        #expect(seen == record.messageIDs)
        #expect(f.writes.isEmpty)
        try await f.cleanup()
    }

    @Test(arguments: [false, true], [false, true])
    func remoteRestoreRedirectsImmediatelyAndAfterDelayedVerification(delayed: Bool, associated: Bool) async throws {
        let f = try await AgentInteractionTestSupport()
        let verifying = LockIsolated(!delayed)
        let recovery = AgentRoleRecovery(file: f.root.appendingPathComponent("resume.json"), paneExists: { id in
            await f.observations.contains { $0.workspacePane.paneID == id.paneID }
        }, launch: { token, saved in
            try await MainActor.run {
                let pane = try f.create(token, pluginID: saved.pluginID, title: "Restored", directory: saved.projectPath)
                f.observations[f.observations.count - 1].conversationID = saved.sessionID
                return pane
            }
        }, locate: { await f.launches[$0] }, inspect: { pane, _ in
            guard verifying.value else { return nil }
            return try await f.catalog.snapshot(refresh: true).first { $0.workspacePane.isSamePane(as: pane) }
        })
        let orbie = await f.orbie(), orbiters = await f.orbiters(recovery: recovery)
        let oldID: String
        if associated {
            try await orbie.create(pluginID: "codex", providerID: nil)
            oldID = try await orbiters.associate(#require(orbie.instance))
        } else {
            orbiters.draft = .init(title: "Expert", goal: "Initial", directory: f.root.path)
            oldID = try await orbiters.create(pluginID: "codex", providerID: nil)
        }
        let oldRecord = try #require(orbiters.record(forChatID: oldID))
        let original = try #require(orbiters.currentInstance(oldRecord))
        try await recovery.capture(original.agentID, descriptor: .init(pluginID: "codex", sessionID: original.conversationID, projectPath: f.root.path, configurationRoot: f.root.path, usesDefaultConfiguration: true), invalidated: false)
        orbiters.drafts[oldID] = "Mac draft"
        orbiters.historyAgentID = oldID
        f.observations = []
        await orbiters.refresh()
        let host = coordinator(f, service: orbie)
        host.orbiters = orbiters
        let restored = try await host.handleOrbieChat(.init(.restore(conversationID: oldID), expectedHostID: f.hostID))
        if delayed {
            #expect(restored.snapshot?.conversationID == oldID)
            verifying.setValue(true)
        }
        let state = try #require(try await host.handleOrbieChat(.init(.snapshot(conversationID: oldID, endingAt: nil), expectedHostID: f.hostID)).snapshot)
        #expect(state.conversationID != oldID && state.redirectedFrom == oldID)
        #expect(state.previousConversationIDs?.contains(oldID) == true)
        #expect(state.instance?.conversationID == original.conversationID)
        #expect(orbiters.historyAgentID == state.conversationID && orbiters.drafts[state.conversationID] == "Mac draft")
        let reopened = await f.orbiters(recovery: recovery)
        #expect(reopened.record(forChatID: oldID)?.id == state.conversationID)
        await #expect(throws: AgentWorkflowError.self) {
            try await host.handleOrbieChat(.init(.send(conversationID: oldID, id: UUID(), text: "Stale retry"), expectedHostID: f.hostID, expectedInstance: original))
        }
        let messageID = UUID(), current = try #require(state.instance)
        _ = try await host.handleOrbieChat(.init(.send(conversationID: oldID, id: messageID, text: "New message"), expectedHostID: f.hostID, expectedInstance: current))
        _ = try await host.handleOrbieChat(.init(.send(conversationID: state.conversationID, id: messageID, text: "New message"), expectedHostID: f.hostID, expectedInstance: current))
        #expect(f.writes.count == 1)
        let receipt = try await host.handleOrbieChat(.init(.receipt(conversationID: oldID, id: messageID), expectedHostID: f.hostID))
        #expect(receipt.acceptedMessageID == messageID)
        try await f.cleanup()
    }

    @Test
    func aSingleReplyThatCannotFitStillProvidesItsAgentAndHistory() async throws {
        let f = try await AgentInteractionTestSupport()
        let seed = await f.orbie()
        try await seed.create(pluginID: "codex", providerID: nil)
        let instance = try #require(seed.instance)
        var record = try #require(seed.record)
        var message = AgentMessage(instance: instance, text: "A quote-heavy reply")
        message.status = .succeeded
        message.answer = String(repeating: "\"", count: OrbieChatWire.maximumAnswerBytes)
        try await f.interaction.store.insert(message)
        record.messageIDs.append(message.id)
        try await OrbieStore(paths: f.paths, hostID: f.hostID).save(record)
        let service = await f.orbie(), host = coordinator(f, service: service)
        let response = try await host.handleOrbieChat(.init(.snapshot(conversationID: "orbie", endingAt: nil)))
        let page = try #require(response.snapshot)
        #expect(page.instance == instance && page.messages.first?.id == message.id)
        #expect(page.messages.first?.answer == nil && page.messages.first?.issue?.contains("encrypted preview limit") == true)
        #expect(try await f.interaction.store.message(message.id)?.answer == message.answer)
        try await f.cleanup()
    }
}
