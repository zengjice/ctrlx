import CtrlxCommon
import CtrlxNetworking
import Foundation

extension AppCoordinator {
    func handleOrbieChat(_ request: ManageOrbieChat, commandID: UUID = UUID(), senderKeyID: String = "00000000-0000-0000-0000-000000000000") async throws -> OrbieChatResponse {
        guard
            request.version == OrbieChatWire.version,
            let hostID = agentRuntimeCatalog?.hostID, let orbie, orbie.record != nil, let messages = agentMessages else {
            throw AgentWorkflowError(agentWorkflowStartupError ?? "Orbie is still starting on this Host. Try again shortly.")
        }
        guard request.expectedHostID == nil || request.expectedHostID == hostID else {
            throw AgentWorkflowError("The Host changed. Reload Orbie before continuing.")
        }
        guard !request.operation.isMutation || request.expectedHostID == hostID else {
            throw AgentWorkflowError("Reload Orbie before changing it on this Host.")
        }
        guard try JSONEncoder().encode(request).count <= request.maximumEncodedBytes else {
            throw AgentWorkflowError("The Orbie request is too large.")
        }
        var response = OrbieChatResponse(hostID: hostID)
        switch request.operation {
        case let .snapshot(conversationID, endingAt):
            response.snapshot = try await orbieChatSnapshot(conversationID, endingAt: endingAt, hostID: hostID)
        case let .snapshotForward(conversationID, startingAt):
            response.snapshot = try await orbieChatSnapshot(conversationID, endingAt: nil, startingAt: startingAt, hostID: hostID)
        case let .send(conversationID, id, text):
            guard let expected = request.expectedInstance, expected.hostID == hostID else {
                throw AgentWorkflowError("Refresh the conversation before sending.")
            }
            guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, text.utf8.count <= OrbieChatWire.maximumInputBytes else {
                throw AgentWorkflowError("Enter a message no larger than 32 KB.")
            }
            if conversationID == OrbieChatWire.mainConversation {
                try validateOrbieCreation(request)
                try await orbie.send(text: text, id: id, expected: expected)
            } else {
                guard let orbiters else { throw AgentWorkflowError("Orbiters are unavailable.") }
                try await orbiters.send(orbieChatCanonicalID(conversationID), text: text, messageID: id, expected: expected)
            }
            let message = try await orbieChatMessage(conversationID, id: id)
            response.acceptedMessageID = message.id
            response.acceptedMessageFailed = message.status == .failed
            response.snapshot = try await orbieChatSnapshot(conversationID, endingAt: nil, hostID: hostID)
        case let .receipt(conversationID, id):
            let ids = try orbieChatMessageIDs(conversationID)
            if ids.contains(id), let message = try await messages.store.message(id) {
                response.acceptedMessageID = message.id
                response.acceptedMessageFailed = message.status == .failed
            }
        case let .stop(conversationID, messageID):
            let message = try await orbieChatMessage(conversationID, id: messageID)
            if conversationID == OrbieChatWire.mainConversation {
                await orbie.endMessage(message)
                if let saved = try await messages.store.message(messageID), saved.isPending {
                    throw AgentWorkflowError(orbie.issue ?? "This message could not be stopped. Refresh and try again.")
                }
            } else {
                guard let orbiters else { throw AgentWorkflowError("Orbiters are unavailable.") }
                try await orbiters.stopWaiting(message)
            }
            response.snapshot = try await orbieChatSnapshot(conversationID, endingAt: nil, hostID: hostID)
        case let .setEnabled(enabled):
            guard !orbie.isBusy else { throw AgentWorkflowError("Orbie is handling another operation.") }
            await orbie.setEnabled(enabled)
            guard orbie.record?.enabled == enabled else { throw AgentWorkflowError(orbie.issue ?? "Orbie could not be updated.") }
            response.snapshot = try await orbieChatSnapshot(OrbieChatWire.mainConversation, endingAt: nil, hostID: hostID)
        case let .create(pluginID, providerID):
            guard OrbieChatWire.engineIDs.contains(pluginID) else {
                throw AgentWorkflowError("Choose a supported Orbie engine.")
            }
            try await orbie.create(pluginID: pluginID, providerID: providerID)
            response.snapshot = try await orbieChatSnapshot(OrbieChatWire.mainConversation, endingAt: nil, hostID: hostID)
        case let .createOrbiter(draft, pluginID, providerID, forkSource):
            guard let orbiters else { throw AgentWorkflowError("Orbiters are unavailable.") }
            let configuration = OrbiterDraft(id: draft.id, title: draft.title, goal: draft.goal, source: draft.source, materials: draft.materials, directory: draft.directory)
            let id = try await orbiters.create(pluginID: pluginID, providerID: providerID, fork: forkSource != nil, requestedSource: forkSource, configuration: configuration)
            response.createdConversationID = id
            response.snapshot = try await orbieChatSnapshot(id, endingAt: nil, hostID: hostID)
        case let .associate(instance):
            guard let orbiters else { throw AgentWorkflowError("Orbiters are unavailable.") }
            let id = try await orbiters.associate(instance)
            response.createdConversationID = id
            response.snapshot = try await orbieChatSnapshot(id, endingAt: nil, hostID: hostID)
        case let .restore(conversationID):
            if conversationID == OrbieChatWire.mainConversation {
                try validateOrbieCreation(request)
                guard !orbie.isBusy else { throw AgentWorkflowError("Orbie is handling another operation.") }
                await orbie.restoreOriginalConversation()
                if let issue = orbie.issue {
                    throw AgentWorkflowError(issue)
                }
            } else {
                guard let orbiters else { throw AgentWorkflowError("Orbiters are unavailable.") }
                try await orbiters.restoreOriginalConversation(orbieChatCanonicalID(conversationID))
            }
            response.snapshot = try await orbieChatSnapshot(conversationID, endingAt: nil, hostID: hostID)
        case .reset:
            try validateOrbieCreation(request)
            guard !orbie.isBusy else { throw AgentWorkflowError("Orbie is handling another operation.") }
            await orbie.resetBinding()
            guard orbie.record?.creation == nil else { throw AgentWorkflowError(orbie.issue ?? "The binding could not be reset.") }
            response.snapshot = try await orbieChatSnapshot(OrbieChatWire.mainConversation, endingAt: nil, hostID: hostID)
        case .clearUnstarted:
            try validateOrbieCreation(request)
            guard !orbie.isBusy else { throw AgentWorkflowError("Orbie is handling another operation.") }
            await orbie.reviewUnstartedRequest()
            guard orbie.record?.pendingMessageID == nil else { throw AgentWorkflowError(orbie.issue ?? "The unstarted request could not be cleared.") }
            response.snapshot = try await orbieChatSnapshot(OrbieChatWire.mainConversation, endingAt: nil, hostID: hostID)
        case let .fileSource(conversationID, messageID):
            let message = try await orbieChatMessage(conversationID, id: messageID)
            guard let current = try orbieChatInstance(conversationID) else {
                throw AgentWorkflowError("The original Agent is unavailable. Restore its conversation before opening files.")
            }
            if windowManager.paneStates[current.paneID] == nil {
                windowManager.updatePaneStates(from: await tmuxService.refreshPanes())
            }
            guard let pane = windowManager.paneStates[current.paneID] else { throw AgentWorkflowError("The source terminal is unavailable.") }
            let context = try AgentMessageFileContext.resolve(saved: message.instance, current: current, pane: pane)
            response.fileSource = .init(messageID: messageID, context: context, instance: current)
        case let .attachments(conversationID, messageID):
            let message = try await orbieChatMessage(conversationID, id: messageID)
            response.attachments = (message.attachments ?? []).map {
                .init(id: $0.metadata.id, name: $0.metadata.name, path: $0.path)
            }
        case let .report(conversationID, messageID):
            guard
                conversationID != OrbieChatWire.mainConversation,
                let record = orbiters?.record(forChatID: conversationID),
                let answer = try await orbieChatMessage(conversationID, id: messageID).answer else {
                throw AgentWorkflowError("This Orbiter has no verified reply to share.")
            }
            response.report = "Summarize this Orbiter reply and identify unverified claims.\nOrbiter: \(record.title)\n\n" + OrbieAgentCatalog.bounded(answer, bytes: 6_000)
        case let .models(conversationID, refresh, selection, expectedSelection, runtimeID):
            guard
                let current = try orbieChatInstance(conversationID), let expected = request.expectedInstance,
                current.matchesConversation(expected), current.workingDirectory == expected.workingDirectory else {
                throw AgentWorkflowError("The Agent conversation changed. Refresh before choosing a model.")
            }
            response.models = try await handleAgentModels(.init(
                workspacePane: current.workspacePane, runtimeID: runtimeID,
                selection: selection, expectedSelection: expectedSelection, refresh: refresh
            ), paneID: current.paneID, expectedConversationID: current.conversationID)
        }
        let ids = try response.snapshot.map { try orbieChatMessageIDs($0.conversationID) } ?? []
        let forward = if case .snapshotForward = request.operation {
            true
        } else {
            false
        }
        return try await fitOrbieChatResponse(response, ids: ids, forward: forward, commandID: commandID, senderKeyID: senderKeyID)
    }

    private func orbieChatCanonicalID(_ id: String) throws -> String {
        guard let record = orbiters?.record(forChatID: id) else { throw AgentWorkflowError("This Orbiter is no longer available.") }
        return record.id
    }

    private func fitOrbieChatResponse(_ response: OrbieChatResponse, ids: [UUID], forward: Bool, commandID: UUID, senderKeyID: String) async throws -> OrbieChatResponse {
        let work = Task.detached(priority: .userInitiated) {
            var result = response
            func frameBytes() throws -> Int {
                try RelayPayloadLimits.encryptedFrameBytes(.commandResponse(.init(commandId: commandID, success: true, orbieChat: result)), senderKeyID: senderKeyID)
            }
            while true {
                try Task.checkCancellation()
                if var page = result.snapshot {
                    if let first = page.messages.first, let index = ids.firstIndex(of: first.id) {
                        page.olderPageEndID = index > 0 ? ids[index - 1] : nil
                    }
                    if let last = page.messages.last, let index = ids.firstIndex(of: last.id) {
                        page.newerPageStartID = index + 1 < ids.count ? ids[index + 1] : nil
                    }
                    result.snapshot = page
                }
                if try frameBytes() <= OrbieChatWire.maximumResponseFrameBytes {
                    return result
                }
                guard var page = result.snapshot else {
                    throw AgentWorkflowError("This reply is too large for remote preview. Open its Agent tab.")
                }
                if page.messages.count > 1 {
                    if forward {
                        page.messages.removeLast()
                    } else {
                        page.messages.removeFirst()
                    }
                } else if let message = page.messages.first, message.answer != nil || !message.activity.isEmpty {
                    page.messages = [.init(
                        id: message.id,
                        text: message.text,
                        answer: nil,
                        pending: message.pending,
                        issue: "This reply exceeds the encrypted preview limit. Open the Agent tab to read its full reply.",
                        actions: message.actions.filter { $0.id != "copy" }
                    )]
                } else {
                    throw AgentWorkflowError("This reply is too large for remote preview. Open its Agent tab.")
                }
                result.snapshot = page
            }
        }
        return try await withTaskCancellationHandler { try await work.value } onCancel: { work.cancel() }
    }

    private func validateOrbieCreation(_ request: ManageOrbieChat) throws {
        guard let id = request.expectedCreationID, orbie?.record?.creation?.id == id else {
            throw AgentWorkflowError("The Orbie binding changed. Reload before continuing.")
        }
    }

    private func orbieChatMessageIDs(_ conversationID: String) throws -> [UUID] {
        if conversationID == OrbieChatWire.mainConversation {
            return orbie?.record?.messageIDs ?? []
        }
        guard let record = orbiters?.record(forChatID: conversationID) else {
            throw AgentWorkflowError("This Orbiter is no longer available. Choose another conversation.")
        }
        return record.messageIDs
    }

    private func orbieChatInstance(_ conversationID: String) throws -> AgentWorkflowInstance? {
        if conversationID == OrbieChatWire.mainConversation {
            return orbie?.instance
        }
        guard let service = orbiters, let record = service.record(forChatID: conversationID) else {
            throw AgentWorkflowError("This Orbiter is no longer available.")
        }
        return service.currentInstance(record)
    }

    private func orbieChatMessage(_ conversationID: String, id: UUID) async throws -> AgentMessage {
        guard try orbieChatMessageIDs(conversationID).contains(id), let message = try await agentMessages?.store.message(id) else {
            throw AgentWorkflowError("This reply does not belong to the selected conversation.")
        }
        return message
    }

    private func orbieChatSnapshot(_ conversationID: String, endingAt: UUID?, startingAt: UUID? = nil, hostID: UUID) async throws -> OrbieChatSnapshot {
        guard let orbie, let messages = agentMessages else { throw AgentWorkflowError("Orbie is unavailable.") }
        await orbie.refresh(inspect: orbie.canRestore || orbie.isRestoring || (orbie.record?.creation != nil && !orbie.hasPendingMessage && orbie.availability != nil))
        await orbiters?.refresh(inspect: conversationID != OrbieChatWire.mainConversation)
        var state = OrbieChatSnapshot(hostID: hostID)
        state.conversationID = conversationID
        state.enabled = orbie.record?.enabled == true
        state.conversations = [.init(id: OrbieChatWire.mainConversation, title: "Orbie")]
            + (orbiters?.agents.prefix(200).map { .init(id: $0.id, title: AgentWorkflowWire.boundedName($0.title)) } ?? [])
        if conversationID == OrbieChatWire.mainConversation {
            state.creationID = orbie.record?.creation?.id
            state.hasCreation = orbie.record?.creation != nil
            state.instance = orbie.instance
            state.binding = orbie.record?.binding
            state.directory = orbie.directory
            state.availability = orbie.availability
            state.issue = orbie.issue ?? orbieSessionPlacementIssue
            state.status = orbie.panelStatus.title
            state.isBusy = orbie.isBusy
            state.canRestore = orbie.canRestore
            state.tabClosed = orbie.tabClosed
            state.hasUnstartedRequest = orbie.record?.pendingMessageID != nil
        } else {
            guard let service = orbiters, let record = service.record(forChatID: conversationID) else {
                throw AgentWorkflowError("This Orbiter is no longer available. Choose another conversation.")
            }
            state.conversationID = record.id
            state.redirectedFrom = record.id == conversationID ? nil : conversationID
            state.previousConversationIDs = record.previousChatIDs
            state.title = AgentWorkflowWire.boundedName(record.title)
            state.creationID = record.creation?.id
            state.hasCreation = true
            state.instance = service.currentInstance(record)
            state.binding = record.binding
            state.directory = record.directory
            state.availability = service.availability(record)
            state.issue = service.issue ?? orbieSessionPlacementIssue
            state.status = service.panelStatus(record).title
            state.isBusy = service.isBusy
            state.canRestore = state.instance == nil && record.agentID != nil && record.agentID.map { !service.restoringAgents.contains($0) } == true
            state.tabClosed = record.agentID.map { service.closedAgents.contains($0) } == true
        }
        let ids = try orbieChatMessageIDs(conversationID)
        let page: AgentMessagePage
        if let startingAt {
            guard let start = ids.firstIndex(of: startingAt) else { throw AgentWorkflowError("This history page is no longer available. Return to the latest messages.") }
            let end = min(ids.count, start + OrbieChatWire.pageSize)
            page = try await messages.store.page(ids, endingAt: ids[end - 1], limit: end - start)
        } else {
            page = try await messages.store.page(ids, endingAt: endingAt, limit: OrbieChatWire.pageSize)
        }
        let titles = Dictionary(uniqueKeysWithValues: (orbiters?.agents ?? []).map { ($0.id, $0.title) })
        let waitingForUser = orbiters?.instances.filter { $0.readiness == .awaitingHuman } ?? []
        let base = state
        let work = Task.detached(priority: .userInitiated) {
            var result = base
            result.olderPageEndID = page.olderPageEndID
            result.messages = page.messages.map { message in
                let presented = AgentMessagePresentation.make(message, agentTitles: titles, offersGiveToOrbie: conversationID != OrbieChatWire.mainConversation, waitingForUser: waitingForUser)
                if let answer = presented.answer, answer.utf8.count > OrbieChatWire.maximumAnswerBytes {
                    return RichChatMessage(
                        id: presented.id,
                        text: presented.text,
                        answer: nil,
                        activity: presented.activity,
                        pending: presented.pending,
                        issue: "This reply exceeds the chat preview limit. Open the Agent tab to read its full reply.",
                        actions: presented.actions.filter { $0.id != "copy" },
                        activityIDs: presented.activityIDs,
                        source: presented.source,
                        completionTurn: presented.completionTurn,
                        recovery: presented.recovery,
                        delegationReports: presented.delegationReports
                    )
                }
                return presented
            }
            return result
        }
        return try await withTaskCancellationHandler { try await work.value } onCancel: { work.cancel() }
    }
}
