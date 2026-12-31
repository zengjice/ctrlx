import CtrlxServerWorkflowsTestSupport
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
struct OrbieChatUnificationRegressionTests {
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

    @Test(arguments: [false, true])
    func rejectingValidateStopsBothTerminalAndNativeWriteBranches(nativeBranch: Bool) async throws {
        let f = try await AgentInteractionTestSupport(nativeChat: true)
        defer { Task { try? await f.cleanup() } }
        _ = try f.create(UUID(), pluginID: "codex", title: "Orbie", directory: "/fixture")
        let current = try #require(try await f.catalog.snapshot(refresh: true).first)
        let message = AgentMessage(instance: current, text: "Delegated work")
        try await f.interaction.send(message, useNativeChat: nativeBranch) {
            throw AgentWorkflowError("Parent changed")
        }
        #expect(f.writes.isEmpty)
        #expect(f.nativeWrites.isEmpty)
        #expect(try await f.interaction.store.message(message.id)?.status == .failed)
    }

    @Test
    func delegationChildUpdateRefreshesSingleReadReportsAndParentRevision() async throws {
        let f = try await AgentInteractionTestSupport()
        defer { Task { try? await f.cleanup() } }
        let orbie = await f.orbie()
        try await orbie.create(pluginID: "codex", providerID: nil)
        let parentInstance = try #require(orbie.instance)
        _ = try f.create(UUID(), pluginID: "codex", title: "Child", directory: "/child")
        let childInstance = try #require(try await f.catalog.snapshot(refresh: true).last)

        let parentID = UUID(), childID = UUID()
        var parent = AgentMessage(id: parentID, instance: parentInstance, text: "Delegate")
        parent.status = .running
        parent.nativeEvent = .init(kind: .submitted, nativeTurnID: "p-turn", transcriptPath: "/p", text: parent.prompt)
        parent.delegations = [.init(
            requestID: UUID(), messageID: childID, fingerprint: Data([1]),
            notify: false, summarize: false, target: childInstance.agentID,
            targetRuntimeID: childInstance.processRuntimeID, targetConversationID: childInstance.conversationID
        )]
        try await f.interaction.store.insert(parent)
        var child = AgentMessage(id: childID, instance: childInstance, text: "Subtask")
        child.status = .running
        try await f.interaction.store.insert(child)

        let revisionBefore = await f.interaction.store.chatRevision(for: parentInstance.agentID)
        try await f.interaction.store.update(childID) {
            $0.status = .failed
            $0.issue = "Child failed"
        }
        let revisionAfter = await f.interaction.store.chatRevision(for: parentInstance.agentID)
        let paged = try await f.interaction.store.page([parentID])
        let single = try await f.interaction.store.messageWithReports(parentID)
        #expect(paged.messages.first?.delegationReports.count == 1)
        #expect(single?.delegationReports.count == 1)
        #expect(revisionBefore != revisionAfter)
    }

    @Test
    func fileContextDiffersFromDisplaySourceAcrossDirectoryChangeAndPaneResume() throws {
        let hostID = UUID()
        let oldPane = WorkspacePaneIdentity(serverID: "s1", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        let newPane = WorkspacePaneIdentity(serverID: "s2", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        let saved = AgentWorkflowInstance(
            hostID: hostID, pluginID: "codex", processID: 1, processRuntimeID: "r1",
            workspacePane: oldPane, paneID: "%1", conversationID: "conv-1",
            displayName: "Orbie", workingDirectory: "/repo-a", capabilities: nil, readiness: .ready
        )
        var movedDir = saved
        movedDir.workingDirectory = "/repo-b"
        var dirPane = PaneState(paneId: "%1", currentPath: "/repo-b", agentSession: .init(paneId: "%1", pluginID: "codex"))
        dirPane.workspaceIdentity = oldPane
        dirPane.claudeSessionID = "conv-1"
        dirPane.agentSession?.detectedProjectPath = "/repo-b"
        #expect(RichChatMessage.Source(saved).matches(.init(movedDir)))
        #expect(throws: AgentWorkflowError.self) {
            try AgentMessageFileContext.resolve(saved: saved, current: movedDir, pane: dirPane)
        }

        let resumedPane = AgentWorkflowInstance(
            hostID: hostID, pluginID: "codex", processID: 2, processRuntimeID: "r2",
            workspacePane: newPane, paneID: "%2", conversationID: "conv-1",
            displayName: "Orbie", workingDirectory: "/repo-a", capabilities: nil, readiness: .ready
        )
        var paneState = PaneState(paneId: "%2", currentPath: "/repo-a", agentSession: .init(paneId: "%2", pluginID: "codex"))
        paneState.workspaceIdentity = newPane
        paneState.claudeSessionID = "conv-1"
        paneState.agentSession?.detectedProjectPath = "/repo-a"
        #expect(!RichChatMessage.Source(saved).matches(.init(resumedPane)))
        #expect(try AgentMessageFileContext.resolve(saved: saved, current: resumedPane, pane: paneState).projectDirectory == "/repo-a")
    }

    @Test
    func remoteMainOrbieFirstSendWithEmptyConversationIDIsAcceptedWhenEngineCreatesOnFirstInput() async throws {
        let f = try await AgentInteractionTestSupport()
        defer { Task { try? await f.cleanup() } }
        f.newConversationHasIdentity = false
        let service = await f.orbie()
        try await service.create(pluginID: "codex", providerID: nil)
        let unbound = try #require(service.instance)
        #expect(unbound.conversationID.isEmpty)
        let host = coordinator(f, service: service)
        let request = ManageOrbieChat(
            .send(conversationID: OrbieChatWire.mainConversation, id: UUID(), text: "Hello first"),
            expectedHostID: f.hostID, expectedCreationID: service.record?.creation?.id, expectedInstance: unbound
        )
        let response = try await host.handleOrbieChat(request)
        #expect(response.acceptedMessageID != nil && f.writes.count == 1)
    }

    @Test
    func stopWaitingReceiptInLegacyAndNegotiatedProtocols() async throws {
        let f = try await AgentInteractionTestSupport()
        defer { Task { try? await f.cleanup() } }
        let service = await f.orbie()
        try await service.create(pluginID: "codex", providerID: nil)
        service.draft = "Long task"
        await service.send()
        let sent = try #require(service.messages.last)
        let host = coordinator(f, service: service)
        _ = try await host.handleOrbieChat(.init(.stop(conversationID: "orbie", messageID: sent.id), expectedHostID: f.hostID))
        #expect(try await f.interaction.store.message(sent.id)?.status == .cancelled)
        let legacyReceipt = try await host.handleOrbieChat(.init(.receipt(conversationID: "orbie", id: sent.id), expectedHostID: f.hostID))
        #expect(legacyReceipt.acceptedMessageID == sent.id)
        #expect(legacyReceipt.acceptedMessageFailed == false)
        let negotiatedReceipt = try await host.handleOrbieChat(.init(
            .chat(conversationID: "orbie", .receipt(sent.id)),
            expectedHostID: f.hostID,
            chatProtocol: AgentChatWire.version
        ))
        #expect(negotiatedReceipt.acceptedMessageID == sent.id)
        #expect(negotiatedReceipt.acceptedMessageFailed == true)
        #expect(negotiatedReceipt.acceptedMessageStatus == .cancelled)
    }

    @Test
    func newOrbiterWithLocalDraftAccessDoesNotReappendInitialGoalOnMigration() async throws {
        let f = try await AgentInteractionTestSupport()
        defer { Task { try? await f.cleanup() } }
        let service = await f.orbie()
        try await service.create(pluginID: "codex", providerID: nil)
        let orbiters = await f.orbiters()
        let host = coordinator(f, service: service)
        host.orbiters = orbiters
        await host.configureLocalOrbieDrafts()
        orbiters.draft = .init(title: "Expert", goal: "Initial goal", directory: f.root.path)
        let id = try await orbiters.create(pluginID: "codex", providerID: nil)
        #expect(host.localOrbieDrafts.draft(host: "local", conversation: id).text == "Initial goal")
        #expect(orbiters.record(forChatID: id)?.draft.isEmpty == true)
        #expect(orbiters.record(forChatID: id)?.creation?.initialInput == "Initial goal")
        host.localOrbieDrafts.setText("Edited by user", host: "local", conversation: id)
        await host.configureLocalOrbieDrafts()
        #expect(host.localOrbieDrafts.draft(host: "local", conversation: id).text == "Edited by user")
    }

    @Test
    func ordinaryMessageWithholdsReceiptWhilePendingWritingOrUncertain() async throws {
        let f = try await AgentInteractionTestSupport(nativeChat: true)
        defer { Task { try? await f.cleanup() } }
        let service = await f.orbie()
        try await service.create(pluginID: "codex", providerID: nil)
        let creationID = try #require(service.record?.creation?.id)
        let instance = try #require(service.instance)
        let host = coordinator(f, service: service)

        // Direct lost Codex RPC reply on an ordinary message must withhold acceptedMessageID,
        // and an in-flight receipt query while .writing must also withhold acceptedMessageID.
        f.nativeReplyLost = true
        let lostID = UUID()
        let inFlightReceipt = LockIsolated<UUID?>(nil)
        f.duringNativeWrite = { [host] in
            let mid = try await host.handleOrbieChat(.init(
                .chat(conversationID: "orbie", .receipt(lostID)),
                expectedHostID: f.hostID,
                expectedCreationID: creationID,
                expectedInstance: instance,
                chatProtocol: AgentChatWire.version
            ))
            inFlightReceipt.setValue(mid.acceptedMessageID)
        }
        let lostResponse = try await host.handleOrbieChat(.init(
            .chat(conversationID: "orbie", .send(id: lostID, text: "Do not lose me")),
            expectedHostID: f.hostID,
            expectedCreationID: creationID,
            expectedInstance: instance,
            chatProtocol: AgentChatWire.version
        ))
        let savedLost = try #require(try await f.interaction.store.message(lostID))
        #expect(inFlightReceipt.value == nil)
        #expect(savedLost.status == .uncertain && !savedLost.hasChatReceipt)
        #expect(lostResponse.acceptedMessageID == nil)

        // Verify .pending and .writing also withhold receipt while .awaitingAcceptance and .running grant it.
        var probe = AgentMessage(instance: instance, text: "Status matrix")
        for status: AgentWorkflowInvocationStatus in [.pending, .writing, .uncertain] {
            probe.status = status
            #expect(!probe.hasChatReceipt)
        }
        for status: AgentWorkflowInvocationStatus in [.awaitingAcceptance, .running, .succeeded, .failed, .cancelled] {
            probe.status = status
            #expect(probe.hasChatReceipt)
        }
        probe.chatDelivery = .followUp
        probe.status = .awaitingAcceptance
        #expect(!probe.hasChatReceipt)
        probe.status = .running
        #expect(!probe.hasChatReceipt)
        probe.status = .succeeded
        #expect(probe.hasChatReceipt)
    }

    @Test
    func delegationRejectsAttachmentOnlyAndInitialDraftWithAttachment() async throws {
        let f = try await AgentInteractionTestSupport()
        defer { Task { try? await f.cleanup() } }
        let service = await f.orbie()
        try await service.create(pluginID: "codex", providerID: nil)
        let orbieInstance = try #require(service.instance)
        var parent = AgentMessage(instance: orbieInstance, text: "Parent request")
        parent.status = .running
        parent.nativeEvent = .init(kind: .submitted, nativeTurnID: "turn-p", transcriptPath: "/t", text: parent.prompt)
        try await f.interaction.store.insert(parent)
        let orbiters = await f.orbiters()
        let host = coordinator(f, service: service)
        host.orbiters = orbiters
        await host.configureLocalOrbieDrafts()

        let dir = f.root.appendingPathComponent("proj")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        orbiters.draft = .init(title: "Worker", goal: "Initial brief", directory: dir.path)
        let delegatedMsgID = UUID()
        let id = try await orbiters.create(pluginID: "codex", providerID: nil, delegatedMessageID: delegatedMsgID)
        let record = try #require(orbiters.record(forChatID: id))
        let workerInstance = try #require(orbiters.currentInstance(record))

        // New delegated Orbiter with unchanged text plus an attachment is rejected.
        host.localOrbieDrafts.setAttachments([.init(name: "spec.png", path: "/tmp/spec.png")], host: "local", conversation: id)
        await #expect(throws: AgentWorkflowError.self) {
            try await orbiters.send(id, text: "Initial brief", messageID: delegatedMsgID, expected: workerInstance, consumesDraft: true, delegationParent: parent.id)
        }
        #expect(f.writes.isEmpty)

        // Existing Orbiter with empty text plus an attachment is rejected via both OrbiterService and OrbieManagementService.
        host.localOrbieDrafts.setText("", host: "local", conversation: id)
        await #expect(throws: AgentWorkflowError.self) {
            try await orbiters.send(id, text: "Follow-up delegation", messageID: UUID(), expected: workerInstance, consumesDraft: false, delegationParent: parent.id)
        }
        let management = OrbieManagementService(orbiters: orbiters, interaction: f.interaction, workflows: { nil })
        await #expect(throws: AgentWorkflowError.self) {
            _ = try await management.delegate([
                "parentMessageID": .string(parent.id.uuidString),
                "requestID": .string(UUID().uuidString),
                "id": .string(id),
                "runtimeID": .string(workerInstance.processRuntimeID),
                "conversationID": .string(workerInstance.conversationID),
                "directory": .string(dir.path),
                "text": .string("CLI delegate with attachment"),
            ], caller: orbieInstance)
        }
        #expect(f.writes.isEmpty)

        // Control: clearing attachments allows delegation on existing Orbiter.
        host.localOrbieDrafts.setAttachments([], host: "local", conversation: id)
        try await orbiters.send(id, text: "Clean delegation", messageID: UUID(), expected: workerInstance, consumesDraft: false, delegationParent: parent.id)
        #expect(f.writes.count == 1)
    }
}
