import CtrlxLoopbackTestSupport
import CtrlxServerWorkflowsTestSupport
import CodexPluginCore
import ConcurrencyExtras
import CtrlxCore
import CtrlxEncryption
import CtrlxNetworking
import CtrlxPluginProtocol
import Dependencies
import Foundation
import Testing
@testable import CtrlxServerCore
@testable import CtrlxServerWorkflows
@testable import CtrlxServerRuntime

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
        #expect(host.orbiePanel.selectedChatID == saved.id && f.launches.isEmpty)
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
        orbiters.historyChatID = oldID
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
        #expect(orbiters.historyChatID == state.conversationID && orbiters.drafts[state.conversationID] == "Mac draft")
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

    @Test
    func negotiatedSnapshotAndSavedTextPreserveLegacyAndRejectUnownedOrUnnegotiatedReads() async throws {
        let f = try await AgentInteractionTestSupport()
        defer { Task { try? await f.cleanup() } }
        let service = await f.orbie()
        try await service.create(pluginID: "codex", providerID: nil)
        let instance = try #require(service.instance)
        var record = try #require(service.record)
        let longAnswer = "🚀 " + String(repeating: "x", count: AgentChatWire.textChunkBytes + 500)
        for i in 0..<15 {
            var message = AgentMessage(instance: instance, text: "Prompt \(i)")
            message.status = .succeeded
            message.answer = i == 14 ? longAnswer : "Short \(i)"
            try await f.interaction.store.insert(message)
            record.messageIDs.append(message.id)
        }
        var foreign = AgentMessage(instance: instance, text: "Foreign")
        foreign.status = .succeeded
        foreign.answer = String(repeating: "z", count: AgentChatWire.textChunkBytes + 100)
        try await f.interaction.store.insert(foreign)
        try await OrbieStore(paths: f.paths, hostID: f.hostID).save(record)
        let refreshed = await f.orbie()
        let host = coordinator(f, service: refreshed)

        // Legacy v1 viewer still receives 3 messages without sharedChatVersion.
        let legacy = try #require(try await host.handleOrbieChat(.init(.snapshot(conversationID: "orbie", endingAt: nil))).snapshot)
        #expect(legacy.sharedChatVersion == nil && legacy.messages.count == 3)

        // Unnegotiated nested .chat is rejected.
        await #expect(throws: AgentWorkflowError.self) {
            try await host.handleOrbieChat(.init(.chat(conversationID: "orbie", .snapshot(endingBefore: nil)), expectedHostID: f.hostID))
        }

        // Negotiated saved snapshot returns 12 messages, bounded references, and readOnlyHistory capability.
        let saved = try #require(try await host.handleOrbieChat(.init(
            .snapshot(conversationID: "orbie", endingAt: nil),
            expectedHostID: f.hostID,
            chatProtocol: AgentChatWire.version,
            historySource: .saved
        )).snapshot)
        #expect(saved.sharedChatVersion == AgentChatWire.version)
        #expect(saved.supports(.readOnlyHistory))
        #expect(saved.historySource == .saved && saved.chat == nil)
        #expect(saved.messages.count == AgentChatWire.pageSize)
        #expect(saved.olderPageEndID == record.messageIDs[2])
        let ref = try #require(saved.textReferences?.first { $0.part == .answer && $0.messageID == record.messageIDs[14] })
        let localEndpoint = host.orbieChatEndpoint()
        let reassembled = try await localEndpoint.text(ref, conversationID: "orbie", hostID: f.hostID, historySource: .saved)
        #expect(reassembled == longAnswer)

        // Cross-role / unowned message UUID is rejected on archived .text.
        let foreignRef = try #require(AgentChatHistory.bounded([.init(id: foreign.id, text: "Foreign", answer: foreign.answer)]).references.first)
        await #expect(throws: AgentWorkflowError.self) {
            try await host.handleOrbieChat(.init(.chat(conversationID: "orbie", .text(foreignRef, offset: 0)), expectedHostID: f.hostID, chatProtocol: AgentChatWire.version, historySource: .saved))
        }
    }

    @Test
    func transformAnswerAndBoundedPreserveEmojiOffsetsAndDelegationReports() {
        let agentID = "\(UUID().uuidString)/\(UUID().uuidString)"
        let seg1 = "🎉 Done [CtrlX Agent: \(agentID)]"
        let seg2 = "Next segment 🌍"
        var builder = AgentChatHistory.Answer()
        builder.append(seg1)
        builder.append(seg2)
        let transformed = AgentChatHistory.transformAnswer(builder.text, starts: builder.segmentStarts, transform: OrbieAgentCatalog.displayAnswer)
        #expect(transformed.text == "🎉 Done \n\nNext segment 🌍")
        #expect(transformed.segmentStarts == ["🎉 Done ".utf16.count + 2])

        let reportMessage = RichChatMessage(
            id: UUID(), text: "Q", answer: String(repeating: "a", count: AgentChatWire.previewBytes + 100),
            delegationReports: ["Worker · Reply received"]
        )
        let bounded = AgentChatHistory.bounded([reportMessage])
        #expect(bounded.messages.first?.delegationReports == ["Worker · Reply received"])
        #expect(bounded.references.count == 1)
    }

    @Test
    func negotiatedRoleSendUsesNativeChatSupportsParentBoundFollowUpAndRejectsTabOnlyOps() async throws {
        let f = try await AgentInteractionTestSupport(nativeChat: true)
        defer { Task { try? await f.cleanup() } }
        let service = await f.orbie()
        try await service.create(pluginID: "codex", providerID: nil)
        let creationID = try #require(service.record?.creation?.id)
        let bound = try #require(service.instance)
        // Terminal draft must not block negotiated Codex native send.
        f.observations[0].readiness = .draft
        let host = coordinator(f, service: service)

        var originCalls = 0
        let originAgent = AgentID(hostID: f.hostID, paneID: UUID())
        let endpoint = host.orbieChatEndpoint {
            originCalls += 1
            return originCalls == 1 ? .init(agent: originAgent, project: "/repo") : nil
        }

        // Probe advertises writeControls and roleFollowUp.
        let probe = try #require(try await endpoint.request(.snapshot(conversationID: "orbie", endingAt: nil), hostID: f.hostID, chatProtocol: AgentChatWire.version).snapshot)
        #expect(probe.supports(.readOnlyHistory) && probe.supports(.writeControls) && probe.supports(.roleFollowUp))

        // Tab-only operations are rejected on Orbie.
        await #expect(throws: AgentWorkflowError.self) {
            try await endpoint.request(.chat(conversationID: "orbie", .insertCommand("/clear")), hostID: f.hostID, chatProtocol: AgentChatWire.version)
        }
        await #expect(throws: AgentWorkflowError.self) {
            try await endpoint.request(.chat(conversationID: "orbie", .navigate(.up)), hostID: f.hostID, chatProtocol: AgentChatWire.version)
        }

        // Main Orbie negotiated send uses native RPC, returns decoupled receipt, and consumes origin once.
        let mainID = UUID()
        let sendResponse = try await endpoint.request(
            .chat(conversationID: "orbie", .send(id: mainID, text: "Main task")),
            hostID: f.hostID, creationID: creationID, instance: bound, chatProtocol: AgentChatWire.version
        )
        #expect(sendResponse.acceptedMessageID == mainID && sendResponse.snapshot == nil)
        #expect(f.nativeWrites.count == 1 && f.writes.isEmpty && originCalls == 1)
        let savedMain = try #require(try await f.interaction.store.message(mainID))
        #expect(savedMain.chatDelivery == nil && savedMain.allowsFollowUp == true)
        #expect(savedMain.prompt.contains("Launch context only"))

        // Receipt does not consume origin again.
        _ = try await endpoint.request(.chat(conversationID: "orbie", .receipt(mainID)), hostID: f.hostID, chatProtocol: AgentChatWire.version)
        #expect(originCalls == 1)

        // Transition A to running with submitted evidence; send follow-up B bound to A.
        try await f.interaction.store.update(mainID) {
            $0.status = .running
            $0.nativeEvent = .init(kind: .submitted, nativeTurnID: "turn-a", transcriptPath: "/t", text: $0.prompt)
        }
        f.observations[0].readiness = .busy
        var busyInstance = bound
        busyInstance.readiness = .busy

        // Missing or wrong expectedParentMessageID is rejected.
        await #expect(throws: AgentWorkflowError.self) {
            try await endpoint.request(.chat(conversationID: "orbie", .send(id: UUID(), text: "No parent")), hostID: f.hostID, creationID: creationID, instance: busyInstance, chatProtocol: AgentChatWire.version)
        }
        await #expect(throws: AgentWorkflowError.self) {
            try await endpoint.request(.chat(conversationID: "orbie", .send(id: UUID(), text: "Wrong parent")), hostID: f.hostID, creationID: creationID, instance: busyInstance, chatProtocol: AgentChatWire.version, expectedParentMessageID: UUID())
        }

        let followUpID = UUID()
        let followUpResponse = try await endpoint.request(
            .chat(conversationID: "orbie", .send(id: followUpID, text: "Refine output")),
            hostID: f.hostID, creationID: creationID, instance: busyInstance, chatProtocol: AgentChatWire.version, expectedParentMessageID: mainID
        )
        #expect(followUpResponse.acceptedMessageID == followUpID && followUpResponse.acceptedMessageStatus == .succeeded)
        #expect(f.nativeWrites.count == 2 && f.nativeWrites.last == "Refine output")
        #expect(service.record?.messageIDs == [mainID])
        let followUpReceipt = try await endpoint.request(.chat(conversationID: "orbie", .receipt(followUpID)), hostID: f.hostID, chatProtocol: AgentChatWire.version)
        #expect(followUpReceipt.acceptedMessageID == followUpID)

        // After A completes, stale follow-up pointing to A is rejected.
        try await f.interaction.store.update(mainID) {
            $0.status = .succeeded
            $0.answer = "Done"
        }
        f.observations[0].readiness = .ready
        await #expect(throws: AgentWorkflowError.self) {
            try await endpoint.request(.chat(conversationID: "orbie", .send(id: UUID(), text: "Too late")), hostID: f.hostID, creationID: creationID, instance: busyInstance, chatProtocol: AgentChatWire.version, expectedParentMessageID: mainID)
        }

        // Legacy v1 send (like Feishu) does not set allowsFollowUp and cannot be followed up.
        let legacyID = UUID()
        _ = try await host.handleOrbieChat(.init(.send(conversationID: "orbie", id: legacyID, text: "Feishu msg"), expectedHostID: f.hostID, expectedCreationID: creationID, expectedInstance: bound))
        let savedLegacy = try #require(try await f.interaction.store.message(legacyID))
        #expect(savedLegacy.allowsFollowUp == nil)
        try await f.interaction.store.update(legacyID) {
            $0.status = .running
            $0.nativeEvent = .init(kind: .submitted, nativeTurnID: "turn-l", transcriptPath: "/t", text: $0.prompt)
        }
        f.observations[0].readiness = .busy
        await #expect(throws: AgentWorkflowError.self) {
            try await endpoint.request(.chat(conversationID: "orbie", .send(id: UUID(), text: "Follow legacy")), hostID: f.hostID, creationID: creationID, instance: busyInstance, chatProtocol: AgentChatWire.version, expectedParentMessageID: legacyID)
        }
    }

    @Test
    func nativeWriteHonorsRevokedInputClaimAndRejectsIdleTurnedBusy() async throws {
        let f = try await AgentInteractionTestSupport(nativeChat: true)
        defer { Task { try? await f.cleanup() } }
        _ = try f.create(UUID(), pluginID: "codex", title: "Orbie", directory: "/fixture")
        let ready = try #require(try await f.catalog.snapshot(refresh: true).first)

        let claim = f.gate.claim(paneID: ready.paneID)
        try await f.gate.human(paneID: ready.paneID) { }
        let claimedMessage = AgentMessage(instance: ready, text: "Auto resume")
        try await f.interaction.send(claimedMessage, inputClaim: claim, useNativeChat: true)
        #expect(f.nativeWrites.isEmpty)
        #expect(try await f.interaction.store.message(claimedMessage.id)?.status == .failed)

        f.observations[0].readiness = .busy
        let idleMessage = AgentMessage(instance: ready, text: "Expected idle")
        try await f.interaction.send(idleMessage, useNativeChat: true)
        #expect(f.nativeWrites.isEmpty)
        #expect(try await f.interaction.store.message(idleMessage.id)?.status == .failed)
    }

    @Test
    func orbieAdapterToHostForwardsCreationIDAndRejectsMismatch() async throws {
        try await withDependencies {
            $0[AgentChatAttachmentStore.self].stage = { files in files.map { "/staged/\($0.name)" } }
        } operation: {
            let f = try await AgentInteractionTestSupport(nativeChat: true)
            defer { Task { try? await f.cleanup() } }
            let service = await f.orbie()
            try await service.create(pluginID: "codex", providerID: nil)
            let creationID = try #require(service.record?.creation?.id)
            let instance = try #require(service.instance)
            let orbiters = await f.orbiters()
            orbiters.draft = .init(title: "Worker", goal: "Task", directory: f.root.path)
            let orbiterID = try await orbiters.create(pluginID: "codex", providerID: nil)
            let orbiterRecord = try #require(orbiters.record(forChatID: orbiterID))
            let orbiterCreationID = try #require(orbiterRecord.creation?.id)
            let orbiterInstance = try #require(orbiters.currentInstance(orbiterRecord))

            let host = coordinator(f, service: service)
            host.orbiters = orbiters
            let endpoint = host.orbieChatEndpoint()
            let negotiation = OrbieChatNegotiation()
            let mainAdapter = ChatSessionAdapter.orbieChat(
                endpoint: endpoint, conversationID: "orbie", expectedHostID: f.hostID,
                title: "Orbie", modelSwitchHostID: "local", negotiation: negotiation,
                loadArtifact: { _, _, _, _ in throw CancellationError() }
            )
            _ = try await mainAdapter.loadSnapshot(ChatPaginationState(), nil, f.hostID, nil, false, false)

            // Matching creationID passes validateOrbieCreation for stageAttachments, respond, and interrupt.
            let staged = try await mainAdapter.stageAttachments?([.init(name: "a.png", data: Data([1, 2]))], instance, creationID)
            #expect(staged == ["/staged/a.png"])
            do {
                _ = try await mainAdapter.respond("missing-form", .askUserQuestion(answers: []), instance, f.hostID, creationID)
                Issue.record("Expected inactive form error")
            } catch {
                #expect(!error.localizedDescription.contains("binding changed"))
            }
            do {
                _ = try await mainAdapter.interrupt(instance, f.hostID, creationID)
                Issue.record("Expected not working error")
            } catch {
                #expect(!error.localizedDescription.contains("binding changed"))
            }

            // Missing or wrong creationID is rejected on main Orbie.
            for badID in [nil, UUID()] as [UUID?] {
                do {
                    _ = try await mainAdapter.stageAttachments?([.init(name: "a.png", data: Data([1]))], instance, badID)
                    Issue.record("Expected creationID mismatch")
                } catch {
                    #expect(error.localizedDescription.contains("The Orbie binding changed"))
                }
            }

            // Orbiter accepts matching creationID and rejects mismatched creationID.
            let orbiterAdapter = ChatSessionAdapter.orbieChat(
                endpoint: endpoint, conversationID: orbiterID, expectedHostID: f.hostID,
                title: "Worker", modelSwitchHostID: "local", negotiation: negotiation,
                loadArtifact: { _, _, _, _ in throw CancellationError() }
            )
            let orbiterStaged = try await orbiterAdapter.stageAttachments?([.init(name: "b.png", data: Data([3]))], orbiterInstance, orbiterCreationID)
            #expect(orbiterStaged == ["/staged/b.png"])
            await #expect(throws: AgentWorkflowError.self) {
                _ = try await orbiterAdapter.stageAttachments?([.init(name: "b.png", data: Data([3]))], orbiterInstance, UUID())
            }
        }
    }

    @Test
    func negotiatedFileSourceChecksLedgerDirectoryAndRechecksAfterAsyncRead() async throws {
        let f = try await AgentInteractionTestSupport()
        defer { Task { try? await f.cleanup() } }
        let dirA = f.root.appendingPathComponent("repoA").path
        let dirB = f.root.appendingPathComponent("repoB").path
        try FileManager.default.createDirectory(atPath: dirA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: dirB, withIntermediateDirectories: true)
        let service = await f.orbie()
        try await service.create(pluginID: "codex", providerID: nil)
        let sessionID = UUID().uuidString.lowercased()
        f.observations[0].conversationID = sessionID
        f.observations[0].workingDirectory = dirA
        await service.refresh(inspect: true)
        let instanceA = try #require(service.instance)

        // Tab-sent ledger message (not in service.record.messageIDs) recorded in dirA.
        var tabInA = AgentMessage(instance: instanceA, text: "Check file in A")
        tabInA.chatDelivery = .turn
        tabInA.status = .succeeded
        tabInA.answer = "See report.md"
        try await f.interaction.store.insert(tabInA)

        // Another Tab-sent ledger message recorded in dirB.
        var instanceB = instanceA
        instanceB.workingDirectory = dirB
        var tabInB = AgentMessage(instance: instanceB, text: "Check file in B")
        tabInB.chatDelivery = .turn
        tabInB.status = .succeeded
        tabInB.answer = "See notes.md"
        try await f.interaction.store.insert(tabInB)

        // Codex rollout JSONL containing tabInA, tabInB, and a ledgerless native TUI turn.
        let codexRoot = f.root.appendingPathComponent("codex-home")
        try FileManager.default.createDirectory(at: codexRoot, withIntermediateDirectories: true)
        let rollout = codexRoot.appendingPathComponent("rollout-\(sessionID).jsonl")
        let lines: [[String: Any]] = [
            ["type": "session_meta", "timestamp": "2026-12-19T10:00:00Z", "payload": ["id": sessionID, "cwd": dirB]],
            ["type": "event_msg", "payload": ["type": "task_started", "turn_id": "t1"]],
            ["type": "response_item", "payload": ["type": "message", "role": "user", "content": [["type": "input_text", "text": tabInA.prompt]]]],
            ["type": "response_item", "payload": ["type": "message", "role": "assistant", "content": [["type": "output_text", "text": "See report.md"]]]],
            ["type": "event_msg", "payload": ["type": "task_complete", "turn_id": "t1"]],
            ["type": "event_msg", "payload": ["type": "task_started", "turn_id": "t2"]],
            ["type": "response_item", "payload": ["type": "message", "role": "user", "content": [["type": "input_text", "text": tabInB.prompt]]]],
            ["type": "response_item", "payload": ["type": "message", "role": "assistant", "content": [["type": "output_text", "text": "See notes.md"]]]],
            ["type": "event_msg", "payload": ["type": "task_complete", "turn_id": "t2"]],
            ["type": "event_msg", "payload": ["type": "task_started", "turn_id": "t3"]],
            ["type": "response_item", "payload": ["type": "message", "role": "user", "content": [["type": "input_text", "text": "Pure TUI turn"]]]],
            ["type": "response_item", "payload": ["type": "message", "role": "assistant", "content": [["type": "output_text", "text": "TUI reply"]]]],
            ["type": "event_msg", "payload": ["type": "task_complete", "turn_id": "t3"]],
        ]
        let payload = try lines.map { try JSONSerialization.data(withJSONObject: $0) + Data([10]) }.reduce(Data(), +)
        try payload.write(to: rollout)

        // Move the live session to dirB.
        f.observations[0].workingDirectory = dirB
        await service.refresh(inspect: true)
        let host = coordinator(f, service: service)
        let registry = PluginRegistry()
        try await registry.enable("codex", host: MockPluginHost(), env: .init(
            pluginRoot: f.root, stateDir: f.root, appVersion: "test",
            settings: JSONEncoder().encode(CodexSettings(exportTelemetry: false)), marketplaceSource: f.root
        ))
        defer { Task { await registry.disable("codex") } }
        host.pluginRegistry = registry
        var agentSessionB = AgentSession(paneId: instanceB.paneID, pluginID: "codex", processRuntimeID: instanceB.processRuntimeID)
        agentSessionB.detectedProjectPath = dirB
        let paneB = PaneState(
            paneId: instanceB.paneID, sessionName: "Orbie", tmuxWindowId: "@1",
            currentPath: dirB,
            agentSession: agentSessionB,
            claudeSessionID: sessionID, workspaceIdentity: instanceB.workspacePane
        )
        host.windowManager.setPaneStatesForPreview([paneB])

        let mutateMidRead = LockIsolated(false)
        try await withDependencies {
            $0[WorkspaceAgentProcessClient.self].invocation = { _, _ in
                .init(executable: "/bin/codex", arguments: [])
            }
            $0[AgentForkHistoryClient.self].locate = { _, _, _ in
                if mutateMidRead.value {
                    await MainActor.run {
                        var moved = paneB
                        moved.currentPath = dirA
                        moved.agentSession?.detectedProjectPath = dirA
                        host.windowManager.setPaneStatesForPreview([moved])
                    }
                }
                return .init(root: codexRoot.path, filePath: rollout.path)
            }
        } operation: {
            // Tab message recorded in dirA must be rejected once the session moved to dirB.
            await #expect(throws: AgentWorkflowError.self) {
                _ = try await host.handleOrbieChat(.init(
                    .fileSource(conversationID: "orbie", messageID: tabInA.id),
                    expectedHostID: f.hostID, chatProtocol: AgentChatWire.version
                ))
            }
            // Tab message recorded in dirB is allowed.
            let allowed = try await host.handleOrbieChat(.init(
                .fileSource(conversationID: "orbie", messageID: tabInB.id),
                expectedHostID: f.hostID, chatProtocol: AgentChatWire.version
            ))
            #expect(allowed.fileSource?.context.projectDirectory == dirB)

            // Ledgerless native TUI message is still allowed in dirB.
            let nativePage = try await host.agentChatMessages(instanceB, request: .init(), appendPendingReceipts: false)
            let tuiRow = try #require(nativePage.messages.first { $0.text == "Pure TUI turn" })
            let tuiAllowed = try await host.handleOrbieChat(.init(
                .fileSource(conversationID: "orbie", messageID: tuiRow.id),
                expectedHostID: f.hostID, chatProtocol: AgentChatWire.version
            ))
            #expect(tuiAllowed.fileSource?.context.projectDirectory == dirB)

            // Mid-read workspace change is rejected by post-await verification.
            host.agentChatHistory = AgentChatHistory()
            mutateMidRead.setValue(true)
            await #expect(throws: AgentWorkflowError.self) {
                _ = try await host.handleOrbieChat(.init(
                    .fileSource(conversationID: "orbie", messageID: tabInB.id),
                    expectedHostID: f.hostID, chatProtocol: AgentChatWire.version
                ))
            }
        }
    }

    @Test
    func closedAgentScansCatalogAndArchivesInsteadOfReturningStaleInstance() async throws {
        let f = try await AgentInteractionTestSupport()
        defer { Task { try? await f.cleanup() } }
        let service = await f.orbie()
        try await service.create(pluginID: "codex", providerID: nil)
        let host = coordinator(f, service: service)
        #expect(service.instance != nil)

        // Simulate closing the Agent without manually calling service.refresh(inspect: true).
        let scansBefore = f.scanCount
        f.observations = []
        let controls = try #require(try await host.handleOrbieChat(.init(
            .chat(conversationID: "orbie", .snapshot(endingBefore: nil)),
            expectedHostID: f.hostID, chatProtocol: AgentChatWire.version,
            controlsOnly: true, historySource: .saved
        )).snapshot)
        #expect(f.scanCount > scansBefore)
        #expect(controls.instance == nil && controls.chat == nil && controls.historySource == .saved)

        let page = try #require(try await host.handleOrbieChat(.init(
            .snapshot(conversationID: "orbie", endingAt: nil),
            expectedHostID: f.hostID, chatProtocol: AgentChatWire.version
        )).snapshot)
        #expect(page.instance == nil && page.historySource == .saved && service.instance == nil)
    }

    @Test
    func unownedTabPendingMessageIsHiddenFromOrbieStopWaitingWhileStillBlocking() async throws {
        let f = try await AgentInteractionTestSupport()
        defer { Task { try? await f.cleanup() } }
        let service = await f.orbie()
        try await service.create(pluginID: "codex", providerID: nil)
        let instance = try #require(service.instance)

        // Insert a pending Tab-sent message (not in service.record.messageIDs).
        var tabPending = AgentMessage(instance: instance, text: "Sent from Tab")
        tabPending.chatDelivery = .turn
        tabPending.status = .running
        try await f.interaction.store.insert(tabPending)

        let host = coordinator(f, service: service)
        let controls = try #require(try await host.handleOrbieChat(.init(
            .chat(conversationID: "orbie", .snapshot(endingBefore: nil)),
            expectedHostID: f.hostID, chatProtocol: AgentChatWire.version,
            controlsOnly: true, historySource: .saved
        )).snapshot)
        let chat = try #require(controls.chat)
        #expect(chat.pendingMessage == nil)
        #expect(chat.inputIssue != nil)
        #expect(chat.canSendWhileBusy != true)

        // Native page also strips "stop" action from unowned Tab pending receipt rows.
        let codexRoot = f.root.appendingPathComponent("codex-pending")
        try FileManager.default.createDirectory(at: codexRoot, withIntermediateDirectories: true)
        let rollout = codexRoot.appendingPathComponent("rollout-\(instance.conversationID).jsonl")
        let header = try JSONSerialization.data(withJSONObject: [
            "type": "session_meta",
            "timestamp": "2026-12-19T10:00:00Z",
            "payload": ["id": instance.conversationID, "cwd": instance.workingDirectory],
        ]) + Data([10])
        try header.write(to: rollout)
        let registry = PluginRegistry()
        try await registry.enable("codex", host: MockPluginHost(), env: .init(
            pluginRoot: f.root, stateDir: f.root, appVersion: "test",
            settings: JSONEncoder().encode(CodexSettings(exportTelemetry: false)), marketplaceSource: f.root
        ))
        defer { Task { await registry.disable("codex") } }
        host.pluginRegistry = registry
        try await withDependencies {
            $0[WorkspaceAgentProcessClient.self].invocation = { _, _ in
                .init(executable: "/bin/codex", arguments: [])
            }
            $0[AgentForkHistoryClient.self].locate = { _, _, _ in
                .init(root: codexRoot.path, filePath: rollout.path)
            }
        } operation: {
            let native = try #require(try await host.handleOrbieChat(.init(
                .snapshot(conversationID: "orbie", endingAt: nil),
                expectedHostID: f.hostID, chatProtocol: AgentChatWire.version
            )).snapshot)
            let nativeChat = try #require(native.chat)
            #expect(nativeChat.pendingMessage == nil && nativeChat.inputIssue != nil)
            let pendingRow = try #require(nativeChat.messages.first { $0.id == tabPending.id })
            #expect(!pendingRow.actions.contains { $0.id == "stop" || $0.id == "attachments" })
        }

        // Control: role-owned main message and follow-up keep pendingMessage visible.
        try await f.interaction.store.update(tabPending.id) { $0.status = .succeeded }
        var main = AgentMessage(instance: instance, text: "Role main")
        main.status = .running
        main.allowsFollowUp = true
        main.nativeEvent = .init(kind: .submitted, nativeTurnID: "tm", transcriptPath: "/tm", text: main.prompt)
        try await f.interaction.store.insert(main)
        var record = try #require(service.record)
        record.messageIDs.append(main.id)
        try await OrbieStore(paths: f.paths, hostID: f.hostID).save(record)
        var followUp = AgentMessage(instance: instance, text: "Role follow-up")
        followUp.chatDelivery = .followUp
        followUp.followUpTo = main.id
        followUp.status = .uncertain
        followUp.issue = "Lost write reply"
        try await f.interaction.store.insert(followUp)
        let refreshed = await f.orbie()
        host.orbie = refreshed
        let ownedControls = try #require(try await host.handleOrbieChat(.init(
            .chat(conversationID: "orbie", .snapshot(endingBefore: nil)),
            expectedHostID: f.hostID, chatProtocol: AgentChatWire.version,
            controlsOnly: true, historySource: .saved, supportsFollowUpParent: true
        )).snapshot)
        #expect(ownedControls.chat?.pendingMessage?.id == followUp.id)
    }

    @Test
    func savedFullPageRevalidatesWhenAgentExitsWithPaneStillPresent() async throws {
        let f = try await AgentInteractionTestSupport()
        defer { Task { try? await f.cleanup() } }
        let service = await f.orbie()
        try await service.create(pluginID: "codex", providerID: nil)
        let instance = try #require(service.instance)
        let host = coordinator(f, service: service)

        // Keep the tmux pane in windowManager (returned to shell: agentSession == nil) while removing the runtime observation.
        let shellPane = PaneState(
            paneId: instance.paneID,
            sessionName: "Orbie",
            tmuxWindowId: "@1",
            currentPath: instance.workingDirectory,
            agentSession: nil,
            claudeSessionID: nil,
            workspaceIdentity: instance.workspacePane
        )
        host.windowManager.setPaneStatesForPreview([shellPane])
        f.observations = []

        let saved = try #require(try await host.handleOrbieChat(.init(
            .snapshot(conversationID: "orbie", endingAt: nil),
            expectedHostID: f.hostID,
            chatProtocol: AgentChatWire.version,
            observesHistory: true,
            historySource: .saved
        )).snapshot)
        #expect(saved.historySource == .saved)
        #expect(saved.instance == nil)
        #expect(service.instance == nil)
    }

    @Test
    func savedFullPageAndControlsShareHistoryRevision() async throws {
        let f = try await AgentInteractionTestSupport()
        defer { Task { try? await f.cleanup() } }
        let service = await f.orbie()
        try await service.create(pluginID: "codex", providerID: nil)
        let instance = try #require(service.instance)
        var message = AgentMessage(instance: instance, text: "Hello")
        message.status = .succeeded
        message.answer = "World"
        try await f.interaction.store.insert(message)
        var record = try #require(service.record)
        record.messageIDs.append(message.id)
        try await OrbieStore(paths: f.paths, hostID: f.hostID).save(record)
        let host = coordinator(f, service: await f.orbie())

        let full1 = try #require(try await host.handleOrbieChat(.init(
            .snapshot(conversationID: "orbie", endingAt: nil),
            expectedHostID: f.hostID,
            chatProtocol: AgentChatWire.version,
            observesHistory: true,
            historySource: .saved
        )).snapshot)
        let controls1 = try #require(try await host.handleOrbieChat(.init(
            .chat(conversationID: "orbie", .snapshot(endingBefore: nil)),
            expectedHostID: f.hostID,
            chatProtocol: AgentChatWire.version,
            controlsOnly: true,
            observesHistory: true,
            historySource: .saved
        )).snapshot)
        let rev1 = try #require(full1.historyRevision)
        #expect(controls1.chat?.historyRevision == rev1)

        // Updating the ledger advances both revisions identically.
        try await f.interaction.store.update(message.id) { $0.answer = "Updated" }
        let full2 = try #require(try await host.handleOrbieChat(.init(
            .snapshot(conversationID: "orbie", endingAt: nil),
            expectedHostID: f.hostID,
            chatProtocol: AgentChatWire.version,
            observesHistory: true,
            historySource: .saved
        )).snapshot)
        let controls2 = try #require(try await host.handleOrbieChat(.init(
            .chat(conversationID: "orbie", .snapshot(endingBefore: nil)),
            expectedHostID: f.hostID,
            chatProtocol: AgentChatWire.version,
            controlsOnly: true,
            observesHistory: true,
            historySource: .saved
        )).snapshot)
        let rev2 = try #require(full2.historyRevision)
        #expect(rev2 != rev1 && controls2.chat?.historyRevision == rev2)

        // Additive field remains optional when decoding older snapshots without historyRevision.
        var json = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(full2)) as? [String: Any])
        json.removeValue(forKey: "historyRevision")
        let legacyDecoded = try JSONDecoder().decode(OrbieChatSnapshot.self, from: JSONSerialization.data(withJSONObject: json))
        #expect(legacyDecoded.historyRevision == nil)
    }

    @Test
    func stageAttachmentsRejectsClosedOrMidStageLostAgentWhenPaneIsAbsent() async throws {
        let f = try await AgentInteractionTestSupport(nativeChat: true)
        defer { Task { try? await f.cleanup() } }
        let service = await f.orbie()
        try await service.create(pluginID: "codex", providerID: nil)
        let creationID = try #require(service.record?.creation?.id)
        let instance = try #require(service.instance)
        let originalObservations = f.observations
        let host = coordinator(f, service: service)
        #expect(host.windowManager.paneStates[instance.paneID] == nil)

        let stageCalls = LockIsolated(0)
        let dropDuringStage = LockIsolated(false)
        try await withDependencies {
            $0[AgentChatAttachmentStore.self].stage = { files in
                stageCalls.withValue { $0 += 1 }
                if dropDuringStage.value {
                    await MainActor.run { f.observations = [] }
                }
                return files.map { "/staged/\($0.name)" }
            }
        } operation: {
            // Control: live observation in catalog succeeds even when paneStates is empty.
            let ok = try await host.handleOrbieChat(.init(
                .chat(conversationID: "orbie", .stageAttachments([.init(name: "ok.png", data: Data([1]))])),
                expectedHostID: f.hostID,
                expectedCreationID: creationID,
                expectedInstance: instance,
                chatProtocol: AgentChatWire.version
            ))
            #expect(ok.attachmentPaths == ["/staged/ok.png"] && stageCalls.value == 1)

            // Closed Agent with stale cached role instance must scan catalog and reject before staging.
            f.observations = []
            let scansBefore = f.scanCount
            await #expect(throws: AgentWorkflowError.self) {
                _ = try await host.handleOrbieChat(.init(
                    .chat(conversationID: "orbie", .stageAttachments([.init(name: "bad.png", data: Data([2]))])),
                    expectedHostID: f.hostID,
                    expectedCreationID: creationID,
                    expectedInstance: instance,
                    chatProtocol: AgentChatWire.version
                ))
            }
            #expect(f.scanCount > scansBefore && stageCalls.value == 1)

            // Agent lost mid-stage must be rejected by the post-stage reload check.
            f.observations = originalObservations
            dropDuringStage.setValue(true)
            await #expect(throws: AgentWorkflowError.self) {
                _ = try await host.handleOrbieChat(.init(
                    .chat(conversationID: "orbie", .stageAttachments([.init(name: "mid.png", data: Data([3]))])),
                    expectedHostID: f.hostID,
                    expectedCreationID: creationID,
                    expectedInstance: instance,
                    chatProtocol: AgentChatWire.version
                ))
            }
            #expect(stageCalls.value == 2)
        }
    }

    @Test
    func negotiatedIdleBotPreparesAndRejectsStaleBotRevision() async throws {
        let f = try await AgentInteractionTestSupport(nativeChat: true)
        defer { Task { try? await f.cleanup() } }
        let service = await f.orbie()
        try await service.create(pluginID: "codex", providerID: nil)
        let host = coordinator(f, service: service)
        let orbiters = await f.orbiters()
        host.orbiters = orbiters
        var bot = OrbiterBot()
        bot.name = "Release Watcher"
        bot.directory = f.root.path
        bot.instructions = "Track release status"
        let record = try await orbiters.saveBot(bot)
        #expect(f.launches.count == 1)

        // Idle Bot snapshot in negotiated v2 must expose botRevision, no alarming historyIssue, and nil availability.
        let idle = try #require(try await host.handleOrbieChat(.init(
            .snapshot(conversationID: record.id, endingAt: nil),
            expectedHostID: f.hostID,
            chatProtocol: AgentChatWire.version
        )).snapshot)
        #expect(idle.botVersion == 1 && idle.botRevision == 1 && idle.instance == nil && idle.availability == nil)
        #expect(idle.chat?.historyIssue == nil)

        // Mismatched revision must fail prepareBot without launching.
        await #expect(throws: AgentWorkflowError.self) {
            _ = try await host.handleOrbieChat(.init(
                .prepareBot(id: record.id, revision: 99),
                expectedHostID: f.hostID,
                chatProtocol: AgentChatWire.version
            ))
        }
        #expect(f.launches.count == 1)

        // Matching revision launches the Bot and returns a live negotiated snapshot.
        let preparedResponse = try await host.handleOrbieChat(.init(
            .prepareBot(id: record.id, revision: 1),
            expectedHostID: f.hostID,
            chatProtocol: AgentChatWire.version
        ))
        let prepared = try #require(preparedResponse.snapshot)
        let liveInstance = try #require(prepared.instance)
        let creationID = try #require(prepared.creationID)
        #expect(f.launches.count == 2 && prepared.botRevision == 1 && prepared.sharedChatVersion == AgentChatWire.version)

        // Editing the Bot increments revision and causes negotiated send with the old revision to fail.
        var edited = try #require(orbiters.record(forChatID: record.id)?.bot)
        edited.instructions = "Track beta releases"
        _ = try await orbiters.saveBot(edited)
        await #expect(throws: AgentWorkflowError.self) {
            _ = try await host.handleOrbieChat(.init(
                .chat(conversationID: record.id, .send(id: UUID(), text: "Stale revision send")),
                expectedHostID: f.hostID,
                expectedCreationID: creationID,
                expectedInstance: liveInstance,
                expectedBotRevision: 1,
                chatProtocol: AgentChatWire.version
            ))
        }
        #expect(f.writes.isEmpty && f.nativeWrites.isEmpty)

        // Preparing with the updated revision (2) and sending with revision 2 succeeds.
        let preparedV2 = try #require(try await host.handleOrbieChat(.init(
            .prepareBot(id: record.id, revision: 2),
            expectedHostID: f.hostID,
            chatProtocol: AgentChatWire.version
        )).snapshot)
        let v2Instance = try #require(preparedV2.instance)
        let v2CreationID = try #require(preparedV2.creationID)
        let sentID = UUID()
        let response = try await host.handleOrbieChat(.init(
            .chat(conversationID: record.id, .send(id: sentID, text: "Fresh revision send")),
            expectedHostID: f.hostID,
            expectedCreationID: v2CreationID,
            expectedInstance: v2Instance,
            expectedBotRevision: 2,
            chatProtocol: AgentChatWire.version
        ))
        #expect(response.acceptedMessageID == sentID && response.acceptedMessageFailed == false)
        #expect(f.nativeWrites.count == 1)
    }

    @Test
    func hostEndpointSupportsBaselineInspectionClearRunNowAndDisabledState() async throws {
        let f = try await AgentInteractionTestSupport()
        let service = await f.orbie()
        try await service.create(pluginID: "codex", providerID: nil)
        let host = coordinator(f, service: service)
        let orbiters = await f.orbiters()
        host.orbiters = orbiters
        let client = host.localBotEndpoint

        let directory = try #require(try await client.request(.orbiterDirectory(offset: 0), hostID: f.hostID).directory)
        #expect(directory.lifecycleVersion == 1 && directory.managementVersion == 1)

        var bot = OrbiterBot()
        bot.name = "Release Watcher"
        bot.instructions = "Check latest release tags"
        let saved = try await client.request(.saveBot(bot), hostID: f.hostID)
        let conversationID = try #require(saved.createdConversationID)

        // Mutations require matching hostID.
        let runID = UUID()
        await #expect(throws: AgentWorkflowError.self) {
            try await client.request(.runBotNow(id: conversationID, revision: 1, messageID: runID))
        }

        // Run Now launches on demand and sends the scheduled check prompt.
        let runResponse = try await client.request(.runBotNow(id: conversationID, revision: 1, messageID: runID), hostID: f.hostID)
        #expect(runResponse.acceptedMessageID == runID)
        let sent = try #require(try await f.interaction.store.message(runID))
        try await f.complete(sent, answer: "Release 5.0\n[CtrlX result: changed]")
        await orbiters.refresh()
        _ = try await orbiters.consumeBotOutcomes()

        // Settings exposes baseline and baselineMessageID.
        let beforeClear = try await client.request(.orbiterSettings(id: conversationID), hostID: f.hostID)
        #expect(beforeClear.baseline == "Release 5.0" && beforeClear.baselineMessageID == runID)

        // Stale expectedBaselineMessageID is rejected over the wire without clearing the current baseline.
        await #expect(throws: AgentWorkflowError.self) {
            try await client.request(.clearBotBaseline(id: conversationID, revision: 1, expectedBaselineMessageID: UUID()), hostID: f.hostID)
        }
        let stillSet = try await client.request(.orbiterSettings(id: conversationID), hostID: f.hostID)
        #expect(stillSet.baseline == "Release 5.0" && stillSet.baselineMessageID == runID)

        // Clear baseline over the wire clears both fields and bumps revision without leaking watermark.
        let cleared = try await client.request(.clearBotBaseline(id: conversationID, revision: 1, expectedBaselineMessageID: runID), hostID: f.hostID)
        #expect(cleared.baseline == nil && cleared.baselineMessageID == nil && cleared.bot?.revision == 2)
        let afterClear = try await client.request(.orbiterSettings(id: conversationID), hostID: f.hostID)
        #expect(afterClear.baseline == nil && afterClear.baselineMessageID == nil && afterClear.bot?.revision == 2)

        // Disabling exposes disabled state in both snapshot conversations and directory entries, and blocks Run Now.
        _ = try await client.request(.changeBotState(id: conversationID, revision: 2, state: .disabled), hostID: f.hostID)
        let snapshot = try #require(try await client.request(.snapshot(conversationID: conversationID, endingAt: nil), hostID: f.hostID).snapshot)
        let entry = try #require(snapshot.conversations.first { $0.id == conversationID })
        #expect(entry.state == .disabled && entry.isDisabled)
        let updatedDirectory = try #require(try await client.request(.orbiterDirectory(offset: 0), hostID: f.hostID).directory)
        #expect(updatedDirectory.bots.first { $0.id == conversationID }?.isDisabled == true)
        await #expect(throws: AgentWorkflowError.self) {
            try await client.request(.runBotNow(id: conversationID, revision: 3, messageID: UUID()), hostID: f.hostID)
        }
        try await f.cleanup()
    }
}
