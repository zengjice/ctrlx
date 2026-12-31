import CtrlxServerCore
import CtrlxServerWorkflows
import CtrlxCore
import CtrlxNetworking
import CtrlxPluginProtocol
import Dependencies
import Foundation

extension AppCoordinator {
    package static let orbieChatCapabilities: [OrbieChatCapability] = [.readOnlyHistory, .writeControls, .roleFollowUp, .stagedAttachmentPreview]
    @TaskLocal package static var orbieChatLocalOrigin: OrbieService.Origin?

    package func configureLocalOrbieDrafts(orbiters overrideOrbiters: OrbiterService? = nil) async {
        let activeOrbiters = overrideOrbiters ?? orbiters
        if let activeOrbiters, activeOrbiters.localDraftAccess == nil {
            let drafts = localOrbieDrafts
            activeOrbiters.localDraftAccess = .init(
                text: { id in drafts.draft(host: "local", conversation: id).text },
                hasAttachments: { id in !drafts.draft(host: "local", conversation: id).attachments.isEmpty },
                hasUnconfirmedAttempt: { id in drafts.draft(host: "local", conversation: id).attempt != nil },
                initializeInitial: { id, creationID, text in
                    drafts.applyInitialDraftIfNeeded(text, creationID: creationID, host: "local", conversation: id)
                },
                migrateKey: { old, new in
                    try? drafts.migrate(host: "local", from: old, to: new)
                },
                consumeInitial: { id, expected in
                    drafts.consumeLocalInitialDraft(expected, host: "local", conversation: id)
                }
            )
        }
        await migrateLocalOrbieDraftsIfNeeded(orbiters: activeOrbiters)
    }

    package func migrateLocalOrbieDraftsIfNeeded(orbiters overrideOrbiters: OrbiterService? = nil) async {
        if let orbie {
            let legacy = orbie.draft.isEmpty ? (orbie.record?.draft ?? "") : orbie.draft
            if !legacy.isEmpty {
                if localOrbieDrafts.migrateLegacyText(legacy, marker: "legacy-orbie-v1", host: "local", conversation: OrbieChatWire.mainConversation) {
                    orbie.draft = ""
                    await orbie.saveDraft()
                }
            }
        }
        if let activeOrbiters = overrideOrbiters ?? orbiters {
            var changed = false
            for record in activeOrbiters.agents {
                let pending = activeOrbiters.drafts[record.id] ?? ""
                let legacy = pending.isEmpty ? record.draft : pending
                guard !legacy.isEmpty else { continue }
                if localOrbieDrafts.migrateLegacyText(legacy, marker: "legacy-orbiter-v1:\(record.id)", host: "local", conversation: record.id) {
                    activeOrbiters.drafts[record.id] = ""
                    changed = true
                }
            }
            if changed {
                await activeOrbiters.saveDrafts()
            }
        }
    }

    package func stageLocalOrbieReport(_ text: String) throws {
        let current = localOrbieDrafts.draft(host: "local", conversation: OrbieChatWire.mainConversation)
        let combined = current.text.isEmpty ? text : current.text + "\n\n" + text
        guard combined.utf8.count <= OrbieChatWire.maximumInputBytes else {
            throw AgentWorkflowError("The Orbie draft is full. Send or shorten it before adding a reply.")
        }
        localOrbieDrafts.setText(combined, host: "local", conversation: OrbieChatWire.mainConversation)
        guard localOrbieDrafts.draft(host: "local", conversation: OrbieChatWire.mainConversation).text == combined else {
            throw AgentWorkflowError("The Orbie draft could not be saved.")
        }
    }

    package func acknowledgeLocalAgentReply(_ completion: MarkHandled) {
        guard
            let instance = completion.expectedInstance,
            windowManager.markRoomHandled(paneId: instance.paneID, completion: completion) else { return }
        Task {
            await connectedViewerManager?.pushSessionStateToAll()
            await broadcastBadgeDecreaseIfNeeded()
        }
    }

    package func orbieChatEndpoint(
        orbiters overrideOrbiters: OrbiterService? = nil,
        takeOrigin: (@MainActor () -> OrbieService.Origin?)? = nil
    ) -> OrbieChatEndpoint {
        .local { [weak self] request in
            guard let self else { throw AgentWorkflowError("The Host is shutting down.") }
            if
                case .chat(OrbieChatWire.mainConversation, .send) = request.operation,
                request.expectedParentMessageID == nil,
                let origin = takeOrigin?() {
                return try await Self.$orbieChatLocalOrigin.withValue(origin) {
                    try await handleOrbieChat(request, orbiters: overrideOrbiters)
                }
            }
            return try await handleOrbieChat(request, orbiters: overrideOrbiters)
        }
    }

    private func resolvedOrbieContext(orbiters overrideOrbiters: OrbiterService?) -> (hostID: UUID, messages: AgentMessageService, catalog: AgentRuntimeCatalog, orbiters: OrbiterService?)? {
        let activeOrbiters = overrideOrbiters ?? orbiters
        guard let messages = agentMessages ?? orbie?.interaction ?? activeOrbiters?.interaction else { return nil }
        let catalog = agentRuntimeCatalog ?? messages.catalog
        return (catalog.hostID, messages, catalog, activeOrbiters)
    }

    package var localBotEndpoint: OrbieChatEndpoint {
        orbieChatEndpoint()
    }

    package func handleOrbieChat(_ request: ManageOrbieChat, commandID: UUID = UUID(), senderKeyID: String = "00000000-0000-0000-0000-000000000000", orbiters overrideOrbiters: OrbiterService? = nil) async throws -> OrbieChatResponse {
        guard
            request.version == OrbieChatWire.version,
            let resolved = resolvedOrbieContext(orbiters: overrideOrbiters) else {
            throw AgentWorkflowError(agentWorkflowStartupError ?? "Orbie is still starting on this Host. Try again shortly.")
        }
        let hostID = resolved.hostID
        let messages = resolved.messages
        let activeOrbiters = resolved.orbiters
        let requiresMainOrbie: Bool = switch request.operation {
        case .setEnabled,
             .create,
             .reset,
             .clearUnstarted: true
        case let .snapshot(id, _),
             let .snapshotForward(id, _),
             let .send(id, _, _),
             let .receipt(id, _),
             let .stop(id, _),
             let .restore(id),
             let .fileSource(id, _),
             let .attachments(id, _),
             let .report(id, _),
             let .models(id, _, _, _, _),
             let .chat(id, _):
            id == OrbieChatWire.mainConversation || overrideOrbiters == nil
        case .createOrbiter,
             .associate,
             .orbiterDirectory,
             .orbiterSettings,
             .orbiterDraft,
             .changeBotState,
             .clearBotBaseline,
             .runBotNow,
             .saveBot,
             .prepareBot,
             .dismissOrbiterSuggestion: overrideOrbiters == nil
        }
        if requiresMainOrbie, orbie?.record == nil {
            throw AgentWorkflowError(agentWorkflowStartupError ?? "Orbie is still starting on this Host. Try again shortly.")
        }
        guard request.expectedHostID == nil || request.expectedHostID == hostID else {
            throw AgentWorkflowError("The Host changed. Reload Orbie before continuing.")
        }
        guard !request.operation.isMutation || request.expectedHostID == hostID else {
            throw AgentWorkflowError("Reload Orbie before changing it on this Host.")
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = .withoutEscapingSlashes
        guard try encoder.encode(request).count <= request.maximumEncodedBytes else {
            throw AgentWorkflowError("The Orbie request is too large.")
        }
        let negotiated = request.chatProtocol == AgentChatWire.version
        var response = OrbieChatResponse(hostID: hostID)
        switch request.operation {
        case let .snapshot(conversationID, endingAt):
            if negotiated {
                response.snapshot = try await negotiatedOrbieChatSnapshot(
                    conversationID,
                    requestedSource: endingAt != nil ? .saved : request.historySource,
                    nativeCursor: nil,
                    savedEndingAt: endingAt,
                    controlsOnly: request.controlsOnly == true,
                    observesHistory: request.observesHistory == true,
                    supportsFollowUpParent: request.supportsFollowUpParent == true,
                    hostID: hostID,
                    messages: messages,
                    catalog: resolved.catalog,
                    orbiters: activeOrbiters
                )
            } else {
                response.snapshot = try await orbieChatSnapshot(conversationID, endingAt: endingAt, hostID: hostID, messages: messages, orbiters: activeOrbiters)
            }
        case let .chat(conversationID, inner):
            guard negotiated else {
                throw AgentWorkflowError("Nested Orbie chat operations require protocol negotiation.")
            }
            switch inner {
            case let .snapshot(endingBefore):
                response.snapshot = try await negotiatedOrbieChatSnapshot(
                    conversationID,
                    requestedSource: request.historySource ?? .native,
                    nativeCursor: endingBefore,
                    savedEndingAt: nil,
                    controlsOnly: request.controlsOnly == true,
                    observesHistory: request.observesHistory == true,
                    supportsFollowUpParent: request.supportsFollowUpParent == true,
                    hostID: hostID,
                    messages: messages,
                    catalog: resolved.catalog,
                    orbiters: activeOrbiters
                )
            case let .text(reference, offset):
                response.text = try await handleOrbieChatText(
                    conversationID: conversationID,
                    reference: reference,
                    offset: offset,
                    request: request,
                    messages: messages,
                    catalog: resolved.catalog,
                    orbiters: activeOrbiters
                )
            case let .send(id, text):
                guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, text.utf8.count <= OrbieChatWire.maximumInputBytes else {
                    throw AgentWorkflowError("Enter a message no larger than 32 KB.")
                }
                if let saved = try await orbieChatOwnedMessage(conversationID, id: id, messages: messages, orbiters: activeOrbiters) {
                    guard saved.instance.hostID == hostID, saved.text == text else {
                        throw AgentWorkflowError("This send request belongs to another message or conversation.")
                    }
                    if let expected = request.expectedInstance {
                        guard saved.instance.matchesSavedReceiptTarget(expected) else {
                            throw AgentWorkflowError("This send request belongs to another conversation.")
                        }
                    }
                    if saved.hasChatReceipt {
                        response.acceptedMessageID = saved.id
                        response.acceptedMessageFailed = saved.status == .failed || saved.status == .cancelled
                        response.acceptedMessageStatus = saved.status
                    }
                    return response
                }
                guard let expected = request.expectedInstance, expected.hostID == hostID else {
                    throw AgentWorkflowError("Refresh the conversation before sending.")
                }
                _ = try await validateRoleMutationTarget(conversationID: conversationID, request: request, hostID: hostID, catalog: resolved.catalog, orbiters: activeOrbiters)
                if expected.readiness == .busy, request.expectedParentMessageID == nil {
                    throw AgentWorkflowError("Refresh the conversation before sending a follow-up.")
                }
                if conversationID == OrbieChatWire.mainConversation {
                    guard let orbie else { throw AgentWorkflowError("Orbie is unavailable.") }
                    try await orbie.send(
                        text: text,
                        id: id,
                        expected: expected,
                        preserveDraft: true,
                        origin: request.expectedParentMessageID == nil ? Self.orbieChatLocalOrigin : nil,
                        useNativeChat: true,
                        allowsFollowUp: true,
                        expectedParentMessageID: request.expectedParentMessageID
                    )
                } else {
                    guard let activeOrbiters else { throw AgentWorkflowError("Orbiters are unavailable.") }
                    try await activeOrbiters.send(
                        orbieChatCanonicalID(conversationID, orbiters: activeOrbiters),
                        text: text,
                        messageID: id,
                        expected: expected,
                        expectedCreationID: request.expectedCreationID,
                        botRevision: request.expectedBotRevision,
                        useNativeChat: true,
                        allowsFollowUp: true,
                        expectedParentMessageID: request.expectedParentMessageID
                    )
                }
                if let saved = try await orbieChatOwnedMessage(conversationID, id: id, messages: messages, orbiters: activeOrbiters), saved.hasChatReceipt {
                    response.acceptedMessageID = saved.id
                    response.acceptedMessageFailed = saved.status == .failed || saved.status == .cancelled
                    response.acceptedMessageStatus = saved.status
                }
                return response
            case let .receipt(id):
                if let saved = try await orbieChatOwnedMessage(conversationID, id: id, messages: messages, orbiters: activeOrbiters), saved.instance.hostID == hostID {
                    if let expected = request.expectedInstance {
                        guard saved.instance.matchesSavedReceiptTarget(expected) else {
                            throw AgentWorkflowError("This receipt belongs to another conversation.")
                        }
                    }
                    if saved.hasChatReceipt {
                        response.acceptedMessageID = saved.id
                        response.acceptedMessageFailed = saved.status == .failed || saved.status == .cancelled
                        response.acceptedMessageStatus = saved.status
                    }
                }
                return response
            case let .stopWaiting(pending):
                guard pending.instance.hostID == hostID else {
                    throw AgentWorkflowError("This saved message belongs to another Host.")
                }
                guard let saved = try await orbieChatOwnedMessage(conversationID, id: pending.id, messages: messages, orbiters: activeOrbiters) else {
                    throw AgentWorkflowError("This reply does not belong to the selected conversation.")
                }
                try await messages.stopWaiting(saved.id, expectedInstance: pending.instance)
                if saved.followUpTo == nil {
                    if conversationID == OrbieChatWire.mainConversation {
                        await orbie?.refresh(inspect: false)
                    } else {
                        await activeOrbiters?.refresh(inspect: false)
                    }
                }
                if let updated = try await messages.store.message(saved.id) {
                    response.acceptedMessageID = updated.id
                    response.acceptedMessageFailed = updated.status == .failed || updated.status == .cancelled
                    response.acceptedMessageStatus = updated.status
                }
                return response
            case let .respond(requestID, value):
                let live = try await validateRoleMutationTarget(conversationID: conversationID, request: request, hostID: hostID, catalog: resolved.catalog, orbiters: activeOrbiters)
                try await performChatRespond(requestID: requestID, value: value, current: live)
                if request.controlsOnly == true {
                    response.snapshot = try await negotiatedOrbieChatSnapshot(
                        conversationID,
                        requestedSource: request.historySource ?? .native,
                        nativeCursor: nil,
                        savedEndingAt: nil,
                        controlsOnly: true,
                        observesHistory: request.observesHistory == true,
                        supportsFollowUpParent: request.supportsFollowUpParent == true,
                        hostID: hostID,
                        messages: messages,
                        catalog: resolved.catalog,
                        orbiters: activeOrbiters
                    )
                } else {
                    return response
                }
            case .interrupt:
                let live = try await validateRoleMutationTarget(conversationID: conversationID, request: request, hostID: hostID, catalog: resolved.catalog, orbiters: activeOrbiters)
                try await performChatInterrupt(current: live)
                return response
            case let .stageAttachments(files):
                let live = try await validateRoleMutationTarget(conversationID: conversationID, request: request, hostID: hostID, catalog: resolved.catalog, orbiters: activeOrbiters)
                response.attachmentPaths = try await performChatStageAttachments(files, expected: live) { [self] in
                    try await validateRoleMutationTarget(conversationID: conversationID, request: request, hostID: hostID, catalog: resolved.catalog, orbiters: activeOrbiters)
                }
                return response
            case let .stagedAttachment(messageID, path):
                response.stagedAttachmentData = try await handleOrbieChatStagedAttachment(
                    conversationID: conversationID,
                    messageID: messageID,
                    path: path,
                    request: request,
                    messages: messages,
                    catalog: resolved.catalog,
                    orbiters: activeOrbiters
                )
            case let .models(refresh, selection, expectedSelection, runtimeID):
                let live = try await validateRoleMutationTarget(conversationID: conversationID, request: request, hostID: hostID, catalog: resolved.catalog, orbiters: activeOrbiters)
                if selection != nil {
                    if let block = roleBlockReason(conversationID: conversationID, orbiters: activeOrbiters) {
                        throw AgentWorkflowError(block)
                    }
                    if let issue = try await messages.modelSwitchAvailability(live.agentID, supportsWorkingSwitch: supportsWorkingModelSwitch(forPane: live.paneID)) {
                        throw AgentWorkflowError(issue)
                    }
                }
                let targetConversationID: String? = if selection != nil {
                    request.expectedModelConversationID
                } else {
                    request.expectedModelConversationID
                        ?? (request.expectedInstance?.conversationID.isEmpty == false ? request.expectedInstance?.conversationID : nil)
                        ?? (live.conversationID.isEmpty ? nil : live.conversationID)
                }
                response.models = try await handleAgentModels(.init(
                    workspacePane: live.workspacePane, runtimeID: runtimeID,
                    selection: selection, expectedSelection: expectedSelection, refresh: refresh,
                    expectedConversationID: targetConversationID
                ), paneID: live.paneID, expectedConversationID: targetConversationID)
                return response
            case .insertCommand,
                 .navigate:
                throw AgentWorkflowError("Native terminal commands and navigation are only available in Agent Tab chat.")
            }
        case let .snapshotForward(conversationID, startingAt):
            response.snapshot = try await orbieChatSnapshot(conversationID, endingAt: nil, startingAt: startingAt, hostID: hostID, messages: messages, orbiters: activeOrbiters)
        case let .send(conversationID, id, text):
            guard let expected = request.expectedInstance, expected.hostID == hostID else {
                throw AgentWorkflowError("Refresh the conversation before sending.")
            }
            guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, text.utf8.count <= OrbieChatWire.maximumInputBytes else {
                throw AgentWorkflowError("Enter a message no larger than 32 KB.")
            }
            if conversationID == OrbieChatWire.mainConversation {
                guard let orbie else { throw AgentWorkflowError("Orbie is unavailable.") }
                try validateOrbieCreation(request)
                try await orbie.send(text: text, id: id, expected: expected)
            } else {
                guard let activeOrbiters else { throw AgentWorkflowError("Orbiters are unavailable.") }
                try await activeOrbiters.send(orbieChatCanonicalID(conversationID, orbiters: activeOrbiters), text: text, messageID: id, expected: expected, botRevision: request.expectedBotRevision)
            }
            let message = try await orbieChatMessage(conversationID, id: id, messages: messages, orbiters: activeOrbiters)
            response.acceptedMessageID = message.id
            response.acceptedMessageFailed = message.status == .failed
            response.snapshot = try await orbieChatSnapshot(conversationID, endingAt: nil, hostID: hostID, messages: messages, orbiters: activeOrbiters)
        case let .receipt(conversationID, id):
            let ids = try orbieChatMessageIDs(conversationID, orbiters: activeOrbiters)
            if ids.contains(id), let message = try await messages.store.message(id) {
                response.acceptedMessageID = message.id
                response.acceptedMessageFailed = message.status == .failed
            }
        case let .stop(conversationID, messageID):
            let message = try await orbieChatMessage(conversationID, id: messageID, messages: messages, orbiters: activeOrbiters)
            if conversationID == OrbieChatWire.mainConversation {
                guard let orbie else { throw AgentWorkflowError("Orbie is unavailable.") }
                await orbie.endMessage(message)
                if let saved = try await messages.store.message(messageID), saved.isPending || saved.recovery?.phase == .resending {
                    throw AgentWorkflowError(orbie.issue ?? "This message could not be stopped. Refresh and try again.")
                }
            } else {
                guard let activeOrbiters else { throw AgentWorkflowError("Orbiters are unavailable.") }
                try await activeOrbiters.stopWaiting(message)
            }
            response.snapshot = try await orbieChatSnapshot(conversationID, endingAt: nil, hostID: hostID, messages: messages, orbiters: activeOrbiters)
        case let .orbiterDirectory(offset):
            guard let activeOrbiters else { throw AgentWorkflowError("Orbiters are unavailable.") }
            try await activeOrbiters.loadIndex()
            let availableEngines = workflowAgentLaunchOptions()
                .filter { OrbieChatWire.engineIDs.contains($0.id) }
                .map { OrbiterEngineOption(id: $0.id, name: $0.name, providers: $0.providers, defaultProviderID: $0.defaultProviderID) }
            response.directory = try activeOrbiters.directory(
                offset: offset,
                engine: orbie?.record?.creation?.pluginID ?? "codex",
                providerID: orbie?.record?.creation?.providerID,
                availableEngines: availableEngines.isEmpty ? nil : availableEngines
            )
        case let .orbiterSettings(id):
            guard let record = activeOrbiters?.record(forChatID: id), let bot = record.bot, bot.effectiveState != .deleted else { throw AgentWorkflowError("This Orbiter is no longer available.") }
            response.bot = bot
            response.baseline = record.baseline
            response.baselineMessageID = record.baseline == nil ? nil : record.baselineMessageID
            response.nextRun = record.nextRun
            response.scheduleIssue = record.scheduleIssue
        case let .orbiterDraft(conversationID, messageID):
            let message = try await orbieChatMessage(conversationID, id: messageID, messages: messages, orbiters: activeOrbiters)
            response.bot = try OrbiterSuggestion.draft(from: message, engine: orbie?.record?.creation?.pluginID ?? "codex", providerID: orbie?.record?.creation?.providerID)
            response.report = message.verifiedBotReply.map { OrbieAgentCatalog.replyExcerpt(OrbieAgentCatalog.displayAnswer($0)) }
        case let .changeBotState(id, revision, state):
            guard let activeOrbiters else { throw AgentWorkflowError("Orbiters are unavailable.") }
            try await activeOrbiters.changeBotState(id, revision: revision, state: state)
        case let .clearBotBaseline(id, revision, expectedBaselineMessageID):
            guard let activeOrbiters else { throw AgentWorkflowError("Orbiters are unavailable.") }
            let record = try await activeOrbiters.clearBotBaseline(id, revision: revision, expectedBaselineMessageID: expectedBaselineMessageID)
            response.bot = record.bot
            response.baseline = record.baseline
            response.baselineMessageID = record.baseline == nil ? nil : record.baselineMessageID
            response.nextRun = record.nextRun
            response.scheduleIssue = record.scheduleIssue
        case let .runBotNow(id, revision, messageID):
            guard let activeOrbiters else { throw AgentWorkflowError("Orbiters are unavailable.") }
            response.acceptedMessageID = try await activeOrbiters.runBotNow(id, revision: revision, messageID: messageID)
        case let .saveBot(bot):
            guard let activeOrbiters else { throw AgentWorkflowError("Orbiters are unavailable.") }
            let record = try await activeOrbiters.saveBot(bot)
            response.bot = record.bot
            response.createdConversationID = record.id
            response.nextRun = record.nextRun
        case let .prepareBot(id, revision):
            guard let activeOrbiters else { throw AgentWorkflowError("Orbiters are unavailable.") }
            _ = try await activeOrbiters.prepareBot(id, revision: revision)
            if negotiated {
                response.snapshot = try await negotiatedOrbieChatSnapshot(
                    id,
                    requestedSource: request.historySource,
                    nativeCursor: nil,
                    savedEndingAt: nil,
                    controlsOnly: false,
                    observesHistory: request.observesHistory == true,
                    supportsFollowUpParent: request.supportsFollowUpParent == true,
                    hostID: hostID,
                    messages: messages,
                    catalog: resolved.catalog,
                    orbiters: activeOrbiters
                )
            } else {
                response.snapshot = try await orbieChatSnapshot(id, endingAt: nil, hostID: hostID, messages: messages, orbiters: activeOrbiters)
            }
        case let .dismissOrbiterSuggestion(messageID):
            let message = try await orbieChatMessage(OrbieChatWire.mainConversation, id: messageID, messages: messages, orbiters: activeOrbiters)
            guard let activeOrbiters, let answer = message.verifiedBotReply, let proposal = OrbiterSuggestion.parse(answer) else {
                throw AgentWorkflowError("The suggestion is no longer available.")
            }
            try await activeOrbiters.dismissSuggestion(proposal.key)
        case let .setEnabled(enabled):
            guard let orbie else { throw AgentWorkflowError("Orbie is unavailable.") }
            guard !orbie.isBusy else { throw AgentWorkflowError("Orbie is handling another operation.") }
            await orbie.setEnabled(enabled)
            guard orbie.record?.enabled == enabled else { throw AgentWorkflowError(orbie.issue ?? "Orbie could not be updated.") }
            response.snapshot = try await orbieChatSnapshot(OrbieChatWire.mainConversation, endingAt: nil, hostID: hostID, messages: messages, orbiters: activeOrbiters)
        case let .create(pluginID, providerID):
            guard let orbie else { throw AgentWorkflowError("Orbie is unavailable.") }
            guard OrbieChatWire.engineIDs.contains(pluginID) else {
                throw AgentWorkflowError("Choose a supported Orbie engine.")
            }
            try await orbie.create(pluginID: pluginID, providerID: providerID)
            response.snapshot = try await orbieChatSnapshot(OrbieChatWire.mainConversation, endingAt: nil, hostID: hostID, messages: messages, orbiters: activeOrbiters)
        case let .createOrbiter(draft, pluginID, providerID, forkSource):
            guard let activeOrbiters else { throw AgentWorkflowError("Orbiters are unavailable.") }
            let configuration = OrbiterDraft(id: draft.id, title: draft.title, goal: draft.goal, source: draft.source, materials: draft.materials, directory: draft.directory)
            let id = try await activeOrbiters.create(pluginID: pluginID, providerID: providerID, fork: forkSource != nil, requestedSource: forkSource, configuration: configuration)
            response.createdConversationID = id
            response.snapshot = try await orbieChatSnapshot(id, endingAt: nil, hostID: hostID, messages: messages, orbiters: activeOrbiters)
        case let .associate(instance):
            guard let activeOrbiters else { throw AgentWorkflowError("Orbiters are unavailable.") }
            let id = try await activeOrbiters.associate(instance)
            response.createdConversationID = id
            response.snapshot = try await orbieChatSnapshot(id, endingAt: nil, hostID: hostID, messages: messages, orbiters: activeOrbiters)
        case let .restore(conversationID):
            if conversationID == OrbieChatWire.mainConversation {
                guard let orbie else { throw AgentWorkflowError("Orbie is unavailable.") }
                try validateOrbieCreation(request)
                guard !orbie.isBusy else { throw AgentWorkflowError("Orbie is handling another operation.") }
                await orbie.restoreOriginalConversation()
                if let issue = orbie.issue {
                    throw AgentWorkflowError(issue)
                }
            } else {
                guard let activeOrbiters else { throw AgentWorkflowError("Orbiters are unavailable.") }
                try await activeOrbiters.restoreOriginalConversation(orbieChatCanonicalID(conversationID, orbiters: activeOrbiters))
            }
            response.snapshot = try await orbieChatSnapshot(conversationID, endingAt: nil, hostID: hostID, messages: messages, orbiters: activeOrbiters)
        case .reset:
            guard let orbie else { throw AgentWorkflowError("Orbie is unavailable.") }
            try validateOrbieCreation(request)
            guard !orbie.isBusy else { throw AgentWorkflowError("Orbie is handling another operation.") }
            await orbie.resetBinding()
            guard orbie.record?.creation == nil else { throw AgentWorkflowError(orbie.issue ?? "The binding could not be reset.") }
            response.snapshot = try await orbieChatSnapshot(OrbieChatWire.mainConversation, endingAt: nil, hostID: hostID, messages: messages, orbiters: activeOrbiters)
        case .clearUnstarted:
            guard let orbie else { throw AgentWorkflowError("Orbie is unavailable.") }
            try validateOrbieCreation(request)
            guard !orbie.isBusy else { throw AgentWorkflowError("Orbie is handling another operation.") }
            await orbie.reviewUnstartedRequest()
            guard orbie.record?.pendingMessageID == nil else { throw AgentWorkflowError(orbie.issue ?? "The unstarted request could not be cleared.") }
            response.snapshot = try await orbieChatSnapshot(OrbieChatWire.mainConversation, endingAt: nil, hostID: hostID, messages: messages, orbiters: activeOrbiters)
        case let .fileSource(conversationID, messageID):
            let ids = try orbieChatMessageIDs(conversationID, orbiters: activeOrbiters)
            let savedMessage: AgentMessage? = ids.contains(messageID) ? try await messages.store.message(messageID) : nil
            guard let current = try orbieChatInstance(conversationID, reply: savedMessage, orbiters: activeOrbiters) else {
                throw AgentWorkflowError("The original Agent is unavailable. Restore its conversation before opening files.")
            }
            if windowManager.paneStates[current.paneID] == nil {
                windowManager.updatePaneStates(from: await tmuxService.refreshPanes())
            }
            guard let pane = windowManager.paneStates[current.paneID] else { throw AgentWorkflowError("The source terminal is unavailable.") }
            if let message = savedMessage {
                let context = try AgentMessageFileContext.resolve(saved: message.instance, current: current, pane: pane)
                response.fileSource = .init(messageID: messageID, context: context, instance: current)
            } else if
                negotiated, !current.conversationID.isEmpty,
                let context = RepositoryFileContext(pane: pane),
                context.pluginID == current.pluginID,
                context.projectDirectory == current.workingDirectory,
                pane.workspaceIdentity?.isSamePane(as: current.workspacePane) == true,
                pane.currentPath == current.workingDirectory,
                (pane.claudeSessionID ?? "") == current.conversationID {
                let detail = try await agentChatMessages(current, request: .init(detail: messageID), knownPage: nil, appendPendingReceipts: false, messages: messages)
                guard detail.messages.contains(where: { $0.id == messageID }) else {
                    throw AgentWorkflowError("This reply does not belong to the selected conversation.")
                }
                guard
                    let refreshedInstance = try orbieChatInstance(conversationID, orbiters: activeOrbiters),
                    refreshedInstance.matchesBinding(current),
                    refreshedInstance.workingDirectory == current.workingDirectory,
                    let refreshedPane = windowManager.paneStates[refreshedInstance.paneID],
                    refreshedPane.workspaceIdentity?.isSamePane(as: current.workspacePane) == true,
                    refreshedPane.currentPath == current.workingDirectory,
                    (refreshedPane.claudeSessionID ?? "") == current.conversationID,
                    let refreshedContext = RepositoryFileContext(pane: refreshedPane),
                    refreshedContext == context else {
                    throw AgentWorkflowError("The original Agent workspace changed while opening this file.")
                }
                if let saved = try await messages.store.message(messageID) {
                    let verifiedContext = try AgentMessageFileContext.resolve(saved: saved.instance, current: refreshedInstance, pane: refreshedPane)
                    response.fileSource = .init(messageID: messageID, context: verifiedContext, instance: refreshedInstance)
                } else {
                    response.fileSource = .init(messageID: messageID, context: refreshedContext, instance: refreshedInstance)
                }
            } else {
                throw AgentWorkflowError("This reply does not belong to the selected conversation.")
            }
        case let .attachments(conversationID, messageID):
            let message = try await orbieChatMessage(conversationID, id: messageID, messages: messages, orbiters: activeOrbiters)
            response.attachments = (message.attachments ?? []).map {
                .init(id: $0.metadata.id, name: $0.metadata.name, path: $0.path)
            }
        case let .report(conversationID, messageID):
            guard
                conversationID != OrbieChatWire.mainConversation,
                let record = activeOrbiters?.record(forChatID: conversationID) else {
                throw AgentWorkflowError("This Orbiter has no verified reply to share.")
            }
            let message = try await orbieChatMessage(conversationID, id: messageID, messages: messages, orbiters: activeOrbiters)
            response.report = try OrbieAgentCatalog.reportDraft(title: record.title, message: message, botID: record.bot?.conversationID)
        case let .models(conversationID, refresh, selection, expectedSelection, runtimeID):
            guard
                let current = try orbieChatInstance(conversationID, orbiters: activeOrbiters), let expected = request.expectedInstance,
                current.matchesExpectedSendTarget(expected) else {
                throw AgentWorkflowError("The Agent conversation changed. Refresh before choosing a model.")
            }
            if selection != nil {
                if let block = roleBlockReason(conversationID: conversationID, orbiters: activeOrbiters) {
                    throw AgentWorkflowError(block)
                }
                if let issue = try await messages.modelSwitchAvailability(current.agentID, supportsWorkingSwitch: supportsWorkingModelSwitch(forPane: current.paneID)) {
                    throw AgentWorkflowError(issue)
                }
            }
            let targetConversationID: String? = if selection != nil {
                request.expectedModelConversationID
            } else {
                request.expectedModelConversationID
                    ?? (request.expectedInstance?.conversationID.isEmpty == false ? request.expectedInstance?.conversationID : nil)
                    ?? (current.conversationID.isEmpty ? nil : current.conversationID)
            }
            response.models = try await handleAgentModels(.init(
                workspacePane: current.workspacePane, runtimeID: runtimeID,
                selection: selection, expectedSelection: expectedSelection, refresh: refresh,
                expectedConversationID: targetConversationID
            ), paneID: current.paneID, expectedConversationID: targetConversationID)
        }
        let ids = try response.snapshot.map { try orbieChatMessageIDs($0.conversationID, orbiters: activeOrbiters) } ?? []
        let forward = if case .snapshotForward = request.operation {
            true
        } else {
            false
        }
        if negotiated, response.snapshot?.sharedChatVersion == AgentChatWire.version {
            return try await fitNegotiatedOrbieChatResponse(response, ids: ids, forward: forward, commandID: commandID, senderKeyID: senderKeyID)
        }
        return try await fitOrbieChatResponse(response, ids: ids, forward: forward, commandID: commandID, senderKeyID: senderKeyID)
    }

    private func orbieChatCanonicalID(_ id: String, orbiters overrideOrbiters: OrbiterService? = nil) throws -> String {
        guard let record = (overrideOrbiters ?? orbiters)?.record(forChatID: id) else { throw AgentWorkflowError("This Orbiter is no longer available.") }
        return record.id
    }

    private func orbieChatRoleContext(main: Bool, orbiters overrideOrbiters: OrbiterService? = nil) -> (titles: [String: String], waitingForUser: [AgentWorkflowInstance], botPolicy: OrbiterSuggestionPolicy) {
        let active = overrideOrbiters ?? orbiters
        let titles = Dictionary(uniqueKeysWithValues: (active?.agents ?? []).map { ($0.id, $0.title) })
        let waitingForUser = active?.instances.filter { $0.readiness == .awaitingHuman } ?? []
        let policy = OrbiterSuggestionPolicy(index: active?.index, main: main)
        return (titles, waitingForUser, policy)
    }

    private nonisolated static func combineRevisions(_ lhs: UUID?, _ rhs: UUID?) -> UUID? {
        switch (lhs, rhs) {
        case let (a?, b?):
            let x = a.uuid, y = b.uuid
            return UUID(uuid: (
                x.0 ^ y.0, x.1 ^ y.1, x.2 ^ y.2, x.3 ^ y.3,
                x.4 ^ y.4, x.5 ^ y.5, x.6 ^ y.6, x.7 ^ y.7,
                x.8 ^ y.8, x.9 ^ y.9, x.10 ^ y.10, x.11 ^ y.11,
                x.12 ^ y.12, x.13 ^ y.13, x.14 ^ y.14, x.15 ^ y.15
            ))
        case let (a?, nil): return a
        case let (nil, b?): return b
        case (nil, nil): return nil
        }
    }

    private func inspectRoleReadOnlyInstance(
        _ candidate: AgentWorkflowInstance,
        catalog: AgentRuntimeCatalog,
        fresh: Bool = false
    ) async throws -> AgentWorkflowInstance {
        let target = AgentChatTarget(workspacePane: candidate.workspacePane, pluginID: candidate.pluginID, conversationID: candidate.conversationID)
        if windowManager.paneStates[candidate.paneID] != nil {
            if fresh {
                return try await inspectChatTarget(target, catalog: catalog)
            }
            return try await agentChatReadChecks.resolve(hostID: catalog.hostID, target: target) { [self] in
                try await inspectChatTarget(target, catalog: catalog)
            }
        }
        // Refresh the runtime catalog when the pane is absent from windowManager so closed
        // or replaced Agents are never served from stale cache (and catalog-only fixtures still match).
        let live = try await catalog.snapshot(refresh: true).first {
            candidate.conversationID.isEmpty
                ? ($0.matchesProcess(candidate) && $0.conversationID.isEmpty)
                : $0.matchesBinding(candidate)
        }
        guard let live else {
            throw AgentWorkflowInspectionUnavailable()
        }
        return live
    }

    private func refreshRoleAfterLostInstance(into state: inout OrbieChatSnapshot, orbiters overrideOrbiters: OrbiterService?) async {
        let activeOrbiters = overrideOrbiters ?? orbiters
        if state.conversationID == OrbieChatWire.mainConversation {
            await orbie?.refresh(inspect: true)
            state.instance = nil
            state.canRestore = orbie?.canRestore == true
            state.tabClosed = orbie?.tabClosed == true
            if let availability = orbie?.availability {
                state.availability = availability
            }
            if let status = orbie?.panelStatus.title {
                state.status = status
            }
        } else {
            await activeOrbiters?.refresh(inspect: true)
            state.instance = nil
            if let service = activeOrbiters, let record = service.record(forChatID: state.conversationID) {
                state.canRestore = record.agentID.map { !service.restoringAgents.contains($0) } == true
                state.tabClosed = record.agentID.map { service.closedAgents.contains($0) } == true
                state.availability = service.availability(record)
                state.status = service.panelStatus(record).title
            } else {
                state.canRestore = false
                state.tabClosed = false
            }
        }
    }

    private nonisolated static func isRoleOwned(_ messageID: UUID, followUpTo: UUID?, roleIDs: Set<UUID>) -> Bool {
        roleIDs.contains(messageID) || followUpTo.map { roleIDs.contains($0) } == true
    }

    private func buildOrbieChatSnapshot(
        hostID: UUID,
        latest: AgentWorkflowInstance,
        history: ChatIndexPage,
        observesHistory: Bool,
        roleIDs: Set<UUID>,
        roleBlock: String?,
        supportsFollowUpParent: Bool,
        messages: AgentMessageService
    ) async throws -> AgentChatSnapshot {
        var chat = try await buildAgentChatSnapshot(
            hostID: hostID,
            latest: latest,
            history: history,
            observesHistory: observesHistory,
            includeHistoryPageID: false,
            includeNavigation: false,
            roleBlock: roleBlock,
            isRoleSession: true,
            allowFollowUp: supportsFollowUpParent && roleBlock == nil,
            supportsFollowUpParent: supportsFollowUpParent,
            messages: messages
        )
        if let pending = chat.pendingMessage {
            let saved = try await messages.store.message(pending.id)
            if !Self.isRoleOwned(pending.id, followUpTo: saved?.followUpTo, roleIDs: roleIDs) {
                chat.pendingMessage = nil
                chat.canSendWhileBusy = nil
                if chat.inputIssue == nil {
                    chat.inputIssue = "This Agent has an unfinished message outside this conversation. Open its terminal to review or stop waiting."
                }
            }
        }
        return chat
    }

    private func roleBlockReason(conversationID: String, orbiters overrideOrbiters: OrbiterService? = nil) -> String? {
        if let orbie {
            guard let record = orbie.record else { return "Loading Orbie…" }
            guard record.enabled else { return "Orbie is disabled on this Mac. Its tab and saved data are kept." }
            if conversationID == OrbieChatWire.mainConversation {
                guard record.creation != nil else { return "Create Orbie on this Mac to begin." }
                if orbie.isRestoring {
                    return "Restoring the original conversation…"
                }
                if orbie.tabClosed {
                    return "The Orbie tab was closed. Restore its original conversation or create a new Orbie."
                }
                guard let target = record.target, let instance = orbie.instance else {
                    return "Orbie may still be starting. Open the Orbie tab to check its status or resume the saved conversation."
                }
                guard target.agentID == instance.agentID else {
                    return "The Orbie tab changed. Refresh Orbie to locate its current terminal."
                }
                if record.pendingMessageID != nil {
                    return "The last submission was not confirmed. Review it before sending another message."
                }
                return nil
            }
        } else if conversationID == OrbieChatWire.mainConversation {
            return "Loading Orbie…"
        }
        guard let service = overrideOrbiters ?? orbiters, let agent = service.record(forChatID: conversationID) else {
            return "This Orbiter is unavailable."
        }
        if let id = agent.agentID, let issue = service.recoveryIssues[id] {
            return issue
        }
        if let id = agent.agentID, service.restoringAgents.contains(id) {
            return "Restoring the original conversation…"
        }
        guard service.currentInstance(agent) != nil else {
            return "This Orbiter is unavailable. Open its tab to check startup or recovery."
        }
        return nil
    }

    private func populateOrbieSnapshotMetadata(_ conversationID: String, hostID: UUID, inspect: Bool, refresh: Bool = true, orbiters overrideOrbiters: OrbiterService? = nil) async throws -> (snapshot: OrbieChatSnapshot, isOrbiter: Bool) {
        let isMain = conversationID == OrbieChatWire.mainConversation
        let activeOrbiters = overrideOrbiters ?? orbiters
        if isMain, orbie == nil {
            throw AgentWorkflowError("Orbie is unavailable.")
        }
        if refresh {
            if let orbie {
                let inspectMain = inspect && (orbie.canRestore || orbie.isRestoring || (orbie.record?.creation != nil && orbie.instance == nil) || (orbie.record?.creation != nil && !orbie.hasPendingMessage && orbie.availability != nil))
                await orbie.refresh(inspect: inspectMain)
            }
            let inspectOrbiters = inspect && !isMain && (activeOrbiters?.record(forChatID: conversationID).flatMap { activeOrbiters?.currentInstance($0) } == nil)
            await activeOrbiters?.refresh(inspect: inspectOrbiters)
        }
        var state = OrbieChatSnapshot(hostID: hostID)
        state.conversationID = conversationID
        state.botVersion = activeOrbiters == nil ? nil : 1
        state.enabled = orbie?.record?.enabled ?? (overrideOrbiters != nil)
        state.conversations = [.init(id: OrbieChatWire.mainConversation, title: "Orbie")]
            + (activeOrbiters?.contacts.prefix(200).map { .init(id: $0.id, title: AgentWorkflowWire.boundedName($0.title), state: $0.bot?.effectiveState) } ?? [])
        if isMain, let orbie {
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
            guard let service = activeOrbiters, let record = service.record(forChatID: conversationID) else {
                throw AgentWorkflowError("This Orbiter is no longer available. Choose another conversation.")
            }
            state.conversationID = record.id
            state.redirectedFrom = record.id == conversationID ? nil : conversationID
            state.botRevision = record.bot?.revision
            state.previousConversationIDs = record.previousChatIDs
            state.title = AgentWorkflowWire.boundedName(record.title)
            state.creationID = record.creation?.id
            state.hasCreation = true
            state.instance = service.currentInstance(record)
            state.binding = record.binding
            state.directory = record.directory
            state.availability = service.availability(record)
            state.issue = service.issue ?? record.collectionIssue ?? record.scheduleIssue ?? orbieSessionPlacementIssue
            state.status = service.panelStatus(record).title
            state.isBusy = service.isBusy
            state.canRestore = state.instance == nil && record.agentID != nil && record.agentID.map { !service.restoringAgents.contains($0) } == true
            state.tabClosed = record.agentID.map { service.closedAgents.contains($0) } == true
            if record.messageIDs.isEmpty {
                state.initialDraft = record.creation?.initialInput
                state.fixedInitialMessageID = record.creation?.vocabularyTask?.messageID
            }
        }
        if
            let instance = state.instance,
            roleBlockReason(conversationID: state.conversationID, orbiters: activeOrbiters) == nil,
            supportsWorkingModelSwitch(forPane: instance.paneID) {
            state.supportsWorkingModelSwitch = true
        }
        return (state, !isMain)
    }

    private func populateSavedOrbiePage(
        into state: inout OrbieChatSnapshot,
        ids: [UUID],
        endingAt: UUID?,
        isOrbiter: Bool,
        observesHistory: Bool = false,
        messages: AgentMessageService,
        orbiters overrideOrbiters: OrbiterService?,
        historyIssue: String? = nil
    ) async throws {
        let page = try await messages.store.page(ids, endingAt: endingAt, limit: AgentChatWire.pageSize)
        let revision: UUID? = if observesHistory, let live = state.instance {
            await messages.store.chatRevision(for: live.agentID)
        } else {
            nil
        }
        let ctx = orbieChatRoleContext(main: !isOrbiter, orbiters: overrideOrbiters)
        if state.botRevision != nil, let last = page.messages.last, ids.last == last.id {
            let source = try orbieChatInstance(state.conversationID, reply: last, orbiters: overrideOrbiters)
            if source != state.instance {
                state.replyInstance = source
            }
        }
        let bounded = await Task.detached(priority: .userInitiated) {
            let presented = page.messages.map {
                AgentMessagePresentation.make($0, agentTitles: ctx.titles, offersGiveToOrbie: isOrbiter, waitingForUser: ctx.waitingForUser, botPolicy: ctx.botPolicy)
            }
            return AgentChatHistory.bounded(presented)
        }.value
        state.historySource = .saved
        state.historyRevision = revision
        state.historyIssue = historyIssue
        state.chat = nil
        state.messages = bounded.messages
        state.textReferences = bounded.references
        state.pendingMessage = page.messages.last(where: \.isPending).map { .init(id: $0.id, instance: $0.instance) }
        state.olderPageEndID = page.olderPageEndID
        if let last = bounded.messages.last, let index = ids.firstIndex(of: last.id) {
            state.newerPageStartID = index + 1 < ids.count ? ids[index + 1] : nil
        } else {
            state.newerPageStartID = nil
        }
    }

    private func orbieChatOwnedMessage(_ conversationID: String, id: UUID, messages: AgentMessageService, orbiters overrideOrbiters: OrbiterService?) async throws -> AgentMessage? {
        let ids = try orbieChatMessageIDs(conversationID, orbiters: overrideOrbiters)
        guard let saved = try await messages.store.message(id) else { return nil }
        if ids.contains(id) {
            return saved
        }
        if let parentID = saved.followUpTo, ids.contains(parentID) {
            return saved
        }
        return nil
    }

    private func validateRoleMutationTarget(
        conversationID: String,
        request: ManageOrbieChat,
        hostID: UUID,
        catalog: AgentRuntimeCatalog,
        orbiters overrideOrbiters: OrbiterService?
    ) async throws -> AgentWorkflowInstance {
        guard let expected = request.expectedInstance, expected.hostID == hostID else {
            throw AgentWorkflowError("Refresh the conversation before continuing.")
        }
        if conversationID == OrbieChatWire.mainConversation {
            try validateOrbieCreation(request)
        } else {
            guard let record = (overrideOrbiters ?? orbiters)?.record(forChatID: conversationID) else {
                throw AgentWorkflowError("This Orbiter is no longer available.")
            }
            if let expectedCreationID = request.expectedCreationID, record.creation?.id != expectedCreationID {
                throw AgentWorkflowError("The Orbiter binding changed. Reload before continuing.")
            }
        }
        guard let current = try orbieChatInstance(conversationID, orbiters: overrideOrbiters) else {
            throw AgentWorkflowError("The source Agent is unavailable. Refresh or restore before continuing.")
        }
        let live: AgentWorkflowInstance
        if windowManager.paneStates[current.paneID] != nil {
            live = try await inspectChatInput(inspectWorkflowInstance(current))
        } else {
            do {
                live = try await inspectRoleReadOnlyInstance(current, catalog: catalog)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                throw AgentWorkflowError("The source Agent is unavailable. Refresh or restore before continuing.")
            }
        }
        guard live.matchesExpectedSendTarget(expected) else {
            throw AgentWorkflowError("The Agent process or conversation changed. Refresh before continuing.")
        }
        return live
    }

    private func negotiatedOrbieChatSnapshot(
        _ conversationID: String,
        requestedSource: OrbieChatHistorySource?,
        nativeCursor: UUID?,
        savedEndingAt: UUID?,
        controlsOnly: Bool,
        observesHistory: Bool,
        supportsFollowUpParent: Bool,
        hostID: UUID,
        messages: AgentMessageService,
        catalog: AgentRuntimeCatalog,
        orbiters overrideOrbiters: OrbiterService?
    ) async throws -> OrbieChatSnapshot {
        var (state, isOrbiter) = try await populateOrbieSnapshotMetadata(
            conversationID,
            hostID: hostID,
            inspect: !controlsOnly,
            refresh: !controlsOnly,
            orbiters: overrideOrbiters
        )
        state.sharedChatVersion = AgentChatWire.version
        state.capabilities = Self.orbieChatCapabilities
        let ids = try orbieChatMessageIDs(state.conversationID, orbiters: overrideOrbiters)
        let roleIDs = Set(ids)
        let block = roleBlockReason(conversationID: state.conversationID, orbiters: overrideOrbiters)

        if requestedSource == .saved {
            if controlsOnly {
                if let candidate = state.instance {
                    do {
                        let live = try await inspectRoleReadOnlyInstance(candidate, catalog: catalog)
                        var history = ChatIndexPage()
                        if observesHistory {
                            history.revision = await messages.store.chatRevision(for: live.agentID)
                        }
                        state.instance = live
                        state.historySource = .saved
                        state.chat = try await buildOrbieChatSnapshot(
                            hostID: hostID, latest: live, history: history, observesHistory: observesHistory,
                            roleIDs: roleIDs, roleBlock: block, supportsFollowUpParent: supportsFollowUpParent,
                            messages: messages
                        )
                    } catch is CancellationError { throw CancellationError() }
                    catch {
                        await refreshRoleAfterLostInstance(into: &state, orbiters: overrideOrbiters)
                        state.historySource = .saved
                        state.chat = nil
                    }
                } else {
                    state.historySource = .saved
                    state.chat = nil
                }
                return state
            }
            if let candidate = state.instance {
                do {
                    state.instance = try await inspectRoleReadOnlyInstance(candidate, catalog: catalog)
                } catch is CancellationError { throw CancellationError() }
                catch {
                    await refreshRoleAfterLostInstance(into: &state, orbiters: overrideOrbiters)
                }
            }
            try await populateSavedOrbiePage(into: &state, ids: ids, endingAt: savedEndingAt, isOrbiter: isOrbiter, observesHistory: observesHistory, messages: messages, orbiters: overrideOrbiters)
            return state
        }

        guard let candidate = state.instance else {
            if controlsOnly {
                state.historySource = .saved
                state.chat = nil
                return state
            }
            let reason: String? = if state.botRevision != nil, state.availability == nil {
                nil
            } else {
                state.isBusy ? "Restoring or updating conversation. Showing saved records." : "Agent is not currently running. Showing saved records."
            }
            try await populateSavedOrbiePage(into: &state, ids: ids, endingAt: nil, isOrbiter: isOrbiter, messages: messages, orbiters: overrideOrbiters, historyIssue: reason)
            return state
        }

        let live: AgentWorkflowInstance
        do {
            live = try await inspectRoleReadOnlyInstance(candidate, catalog: catalog)
        } catch is CancellationError { throw CancellationError() }
        catch {
            if controlsOnly {
                throw error
            }
            await refreshRoleAfterLostInstance(into: &state, orbiters: overrideOrbiters)
            try await populateSavedOrbiePage(into: &state, ids: ids, endingAt: nil, isOrbiter: isOrbiter, messages: messages, orbiters: overrideOrbiters, historyIssue: "Native history unavailable (\(error.localizedDescription)). Showing saved records.")
            return state
        }

        let ledgerRevision = await messages.store.chatRevision(for: live.agentID)
        var history = ChatIndexPage()
        if controlsOnly {
            if observesHistory {
                history.revision = Self.combineRevisions(agentChatIndex?.revision(for: live), ledgerRevision)
            }
        } else {
            let ctx = orbieChatRoleContext(main: !isOrbiter, orbiters: overrideOrbiters)
            do {
                // Role pages depend on dynamic delegation reports, Orbiter titles and recovery
                // state, so disable knownHistoryPage early returns before reading the index.
                history = try await agentChatMessages(
                    live,
                    request: .init(before: nativeCursor),
                    knownPage: nil,
                    appendPendingReceipts: true,
                    onLedgerMatch: { row, saved in
                        guard roleIDs.contains(saved.id) else {
                            return RichChatMessage(
                                id: saved.id, text: saved.retryOf == nil ? saved.text : "",
                                answer: row.answer ?? saved.answer, answerSegmentStarts: row.answerSegmentStarts,
                                activity: row.activity, pending: saved.isPending, issue: saved.issue ?? row.issue,
                                actions: row.actions, activityIDs: row.activityIDs, source: row.source,
                                completionTurn: saved.completionTurn, recovery: saved.recovery,
                                delegationReports: saved.delegationReports.isEmpty ? nil : saved.delegationReports.map { $0.displayText(waitingForUser: ctx.waitingForUser) },
                                isVerifiedBotReply: saved.verifiedBotReply != nil
                            )
                        }
                        return AgentMessagePresentation.decorate(row, saved: saved, agentTitles: ctx.titles, offersGiveToOrbie: isOrbiter, waitingForUser: ctx.waitingForUser, botPolicy: ctx.botPolicy)
                    },
                    onPendingReceipt: { pending in
                        guard Self.isRoleOwned(pending.id, followUpTo: pending.followUpTo, roleIDs: roleIDs) else {
                            let item = AgentMessagePresentation.make(pending, agentTitles: [:], offersGiveToOrbie: false)
                            return RichChatMessage(
                                id: item.id, text: item.text, answer: item.answer, answerSegmentStarts: item.answerSegmentStarts,
                                activity: item.activity, pending: item.pending, issue: item.issue,
                                actions: item.actions.filter { $0.id != "stop" && $0.id != "attachments" },
                                activityIDs: item.activityIDs, source: item.source,
                                completionTurn: item.completionTurn, recovery: item.recovery,
                                delegationReports: item.delegationReports,
                                isVerifiedBotReply: item.isVerifiedBotReply
                            )
                        }
                        return AgentMessagePresentation.make(pending, agentTitles: ctx.titles, offersGiveToOrbie: isOrbiter && roleIDs.contains(pending.id), waitingForUser: ctx.waitingForUser, botPolicy: ctx.botPolicy)
                    },
                    messages: messages
                )
                history.revision = Self.combineRevisions(history.revision, ledgerRevision)
            } catch is CancellationError { throw CancellationError() }
            catch {
                let message = error.localizedDescription
                if nativeCursor == nil, requestedSource == nil {
                    try await populateSavedOrbiePage(into: &state, ids: ids, endingAt: nil, isOrbiter: isOrbiter, observesHistory: observesHistory, messages: messages, orbiters: overrideOrbiters, historyIssue: "Native history unavailable (\(message)). Showing saved records.")
                    return state
                }
                history.issue = message
                history.invalidAnchor = error is AgentChatSourceError || (error as? CocoaError)?.code == .fileReadNoSuchFile
                history.revision = ledgerRevision
            }
        }
        let verified: AgentWorkflowInstance
        if controlsOnly {
            verified = live
        } else {
            do {
                verified = try await inspectRoleReadOnlyInstance(live, catalog: catalog)
            } catch is CancellationError { throw CancellationError() }
            catch {
                await refreshRoleAfterLostInstance(into: &state, orbiters: overrideOrbiters)
                if nativeCursor == nil, requestedSource == nil {
                    try await populateSavedOrbiePage(into: &state, ids: ids, endingAt: nil, isOrbiter: isOrbiter, messages: messages, orbiters: overrideOrbiters, historyIssue: "The Agent is no longer running. Showing saved records.")
                    return state
                }
                throw AgentWorkflowError("The Agent changed while loading its history. Refresh the conversation.")
            }
        }
        guard live.matchesBinding(verified), live.workingDirectory == verified.workingDirectory else {
            throw AgentWorkflowError("The Agent changed while loading its history. Refresh the conversation.")
        }
        state.instance = verified
        if state.botRevision != nil, let lastID = ids.last, let last = try await messages.store.message(lastID) {
            let source = try orbieChatInstance(state.conversationID, reply: last, orbiters: overrideOrbiters)
            if source != verified {
                state.replyInstance = source
            }
        }
        state.historySource = .native
        state.messages = []
        state.textReferences = nil
        state.olderPageEndID = nil
        state.newerPageStartID = nil
        state.chat = try await buildOrbieChatSnapshot(
            hostID: hostID,
            latest: verified,
            history: history,
            observesHistory: observesHistory,
            roleIDs: roleIDs,
            roleBlock: block,
            supportsFollowUpParent: supportsFollowUpParent,
            messages: messages
        )
        return state
    }

    private func handleOrbieChatText(
        conversationID: String,
        reference: AgentChatTextReference,
        offset: Int,
        request: ManageOrbieChat,
        messages: AgentMessageService,
        catalog: AgentRuntimeCatalog,
        orbiters overrideOrbiters: OrbiterService?
    ) async throws -> AgentChatTextPage {
        let isOrbiter = conversationID != OrbieChatWire.mainConversation
        let ids = try orbieChatMessageIDs(conversationID, orbiters: overrideOrbiters)
        let roleIDs = Set(ids)
        let ctx = orbieChatRoleContext(main: !isOrbiter, orbiters: overrideOrbiters)
        let current = try orbieChatInstance(conversationID, orbiters: overrideOrbiters)
        if request.historySource == .saved || current == nil {
            guard roleIDs.contains(reference.messageID), let saved = try await messages.store.messageWithReports(reference.messageID) else {
                throw AgentWorkflowError("This reply does not belong to the selected conversation.")
            }
            let presented = AgentMessagePresentation.make(saved, agentTitles: ctx.titles, offersGiveToOrbie: isOrbiter, waitingForUser: ctx.waitingForUser, botPolicy: ctx.botPolicy)
            let page = try await Task.detached(priority: .userInitiated) {
                try AgentChatHistory.text(reference, offset: offset, messages: [presented])
            }.value
            guard try orbieChatMessageIDs(conversationID, orbiters: overrideOrbiters).contains(reference.messageID) else {
                throw AgentWorkflowError("This reply is no longer in the selected conversation.")
            }
            return page
        }
        guard let candidate = current else { throw AgentWorkflowError("The source Agent is unavailable.") }
        if let expected = request.expectedInstance {
            guard
                expected.matchesBinding(candidate) || expected.matchesConversation(candidate)
                || (expected.conversationID.isEmpty && expected.matchesProcess(candidate)) else {
                throw AgentWorkflowError("The Agent conversation changed. Refresh before loading text.")
            }
        }
        let live = try await inspectRoleReadOnlyInstance(candidate, catalog: catalog)
        let history = try await agentChatMessages(
            live,
            request: .init(detail: reference.messageID),
            knownPage: nil,
            appendPendingReceipts: true,
            onLedgerMatch: { row, saved in
                guard roleIDs.contains(saved.id) else {
                    return RichChatMessage(
                        id: saved.id, text: saved.retryOf == nil ? saved.text : "",
                        answer: row.answer ?? saved.answer, answerSegmentStarts: row.answerSegmentStarts,
                        activity: row.activity, pending: saved.isPending, issue: saved.issue ?? row.issue,
                        actions: row.actions, activityIDs: row.activityIDs, source: row.source,
                        completionTurn: saved.completionTurn, recovery: saved.recovery,
                        delegationReports: saved.delegationReports.isEmpty ? nil : saved.delegationReports.map { $0.displayText(waitingForUser: ctx.waitingForUser) },
                        isVerifiedBotReply: saved.verifiedBotReply != nil
                    )
                }
                return AgentMessagePresentation.decorate(row, saved: saved, agentTitles: ctx.titles, offersGiveToOrbie: isOrbiter, waitingForUser: ctx.waitingForUser, botPolicy: ctx.botPolicy)
            },
            onPendingReceipt: { pending in
                guard roleIDs.contains(pending.id) else {
                    return AgentMessagePresentation.make(pending, agentTitles: [:], offersGiveToOrbie: false)
                }
                return AgentMessagePresentation.make(pending, agentTitles: ctx.titles, offersGiveToOrbie: isOrbiter, waitingForUser: ctx.waitingForUser, botPolicy: ctx.botPolicy)
            },
            messages: messages
        )
        let verified = try await inspectRoleReadOnlyInstance(live, catalog: catalog)
        guard live.matchesBinding(verified), live.workingDirectory == verified.workingDirectory else {
            throw AgentWorkflowError("The Agent changed while loading its text. Refresh before trying again.")
        }
        let rows = history.messages
        return try await Task.detached(priority: .userInitiated) {
            try AgentChatHistory.text(reference, offset: offset, messages: rows)
        }.value
    }

    private func handleOrbieChatStagedAttachment(
        conversationID: String,
        messageID: UUID,
        path: String,
        request: ManageOrbieChat,
        messages: AgentMessageService,
        catalog: AgentRuntimeCatalog,
        orbiters overrideOrbiters: OrbiterService?
    ) async throws -> Data? {
        guard
            path.utf8.count <= 4_096,
            let parts = ChatStagedAttachmentParser.components(for: path),
            ChatStagedAttachmentParser.isImageFilename(parts.filename) else {
            return nil
        }
        let ids = try orbieChatMessageIDs(conversationID, orbiters: overrideOrbiters)
        let roleIDs = Set(ids)
        let current = try orbieChatInstance(conversationID, orbiters: overrideOrbiters)
        let usedSavedBranch = request.historySource == .saved || current == nil
        var usedSavedFallback = false
        var verifiedLive: AgentWorkflowInstance?
        let messageText: String?
        if usedSavedBranch {
            guard roleIDs.contains(messageID), let saved = try await messages.store.messageWithReports(messageID) else {
                return nil
            }
            guard try orbieChatMessageIDs(conversationID, orbiters: overrideOrbiters).contains(messageID) else {
                return nil
            }
            messageText = saved.retryOf == nil ? saved.text : ""
        } else {
            guard let candidate = current else { return nil }
            if let expected = request.expectedInstance {
                guard
                    expected.matchesBinding(candidate) || expected.matchesConversation(candidate)
                    || (expected.conversationID.isEmpty && expected.matchesProcess(candidate)) else {
                    throw AgentWorkflowError("The Agent conversation changed. Refresh before loading attachment previews.")
                }
            }
            let live = try await inspectRoleReadOnlyInstance(candidate, catalog: catalog)
            var foundText: String?
            do {
                let history = try await agentChatMessages(
                    live,
                    request: .init(detail: messageID),
                    knownPage: nil,
                    appendPendingReceipts: true,
                    messages: messages
                )
                foundText = history.messages.first(where: { $0.id == messageID })?.text
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                // Fall back to saved ledger if the message has not reached native history yet.
            }
            if
                foundText == nil,
                roleIDs.contains(messageID),
                let saved = try await messages.store.messageWithReports(messageID) {
                usedSavedFallback = true
                foundText = saved.retryOf == nil ? saved.text : ""
            }
            let verified = try await inspectRoleReadOnlyInstance(live, catalog: catalog)
            guard live.matchesBinding(verified), live.workingDirectory == verified.workingDirectory else {
                throw AgentWorkflowError("The Agent changed while loading an attachment preview. Refresh before trying again.")
            }
            verifiedLive = live
            messageText = foundText
        }
        guard
            let text = messageText,
            ChatStagedAttachmentParser.extractAttachments(from: text).contains(where: { $0.rawPath == path && $0.isImage }) else {
            return nil
        }
        @Dependency(AgentChatAttachmentStore.self) var attachments
        let data = try await attachments.readPreview(path)
        try Task.checkCancellation()
        // Final post-read authorization re-check so role binding/creation/membership changes
        // during async file read, decode, or downscale cannot return stale image bytes (P2-9).
        if let expectedCreationID = request.expectedCreationID {
            let currentCreationID: UUID? = if conversationID == OrbieChatWire.mainConversation {
                orbie?.record?.creation?.id
            } else {
                (overrideOrbiters ?? orbiters)?.record(forChatID: conversationID)?.creation?.id
            }
            guard currentCreationID == expectedCreationID else {
                throw AgentWorkflowError("The conversation binding changed while loading an attachment preview. Reload before continuing.")
            }
        }
        if usedSavedBranch {
            guard
                try orbieChatMessageIDs(conversationID, orbiters: overrideOrbiters).contains(messageID),
                let refreshedSaved = try await messages.store.messageWithReports(messageID),
                refreshedSaved.retryOf == nil else {
                return nil
            }
        } else if let live = verifiedLive {
            guard
                let afterInstance = try orbieChatInstance(conversationID, orbiters: overrideOrbiters),
                live.matchesBinding(afterInstance),
                live.workingDirectory == afterInstance.workingDirectory else {
                throw AgentWorkflowError("The Agent changed while loading an attachment preview. Refresh before trying again.")
            }
            let afterVerified = try await inspectRoleReadOnlyInstance(live, catalog: catalog, fresh: true)
            guard live.matchesBinding(afterVerified), live.workingDirectory == afterVerified.workingDirectory else {
                throw AgentWorkflowError("The Agent changed while loading an attachment preview. Refresh before trying again.")
            }
            if usedSavedFallback {
                guard try orbieChatMessageIDs(conversationID, orbiters: overrideOrbiters).contains(messageID) else {
                    return nil
                }
            }
        }
        return data
    }

    private func fitNegotiatedOrbieChatResponse(_ response: OrbieChatResponse, ids: [UUID], forward: Bool, commandID: UUID, senderKeyID: String) async throws -> OrbieChatResponse {
        try await Self.fitEncryptedChatResponse(
            response,
            limit: OrbieChatWire.maximumResponseFrameBytes,
            commandID: commandID,
            senderKeyID: senderKeyID,
            beforeMeasure: { current in
                guard var page = current.snapshot, page.historySource == .saved else { return }
                if let first = page.messages.first, let index = ids.firstIndex(of: first.id) {
                    page.olderPageEndID = index > 0 ? ids[index - 1] : nil
                }
                if let last = page.messages.last, let index = ids.firstIndex(of: last.id) {
                    page.newerPageStartID = index + 1 < ids.count ? ids[index + 1] : nil
                }
                current.snapshot = page
            },
            envelope: { CommandResponseMessage(commandId: $0, success: true, orbieChat: $1) },
            trim: { current in
                if current.stagedAttachmentData != nil {
                    current.stagedAttachmentData = nil
                    return
                }
                guard var page = current.snapshot else {
                    throw AgentWorkflowError("This reply is too large for remote preview. Open its Agent tab.")
                }
                if page.historySource == .native, var chat = page.chat {
                    guard Self.trimAgentChatSnapshot(&chat, replaceOversizedSingle: true) else {
                        throw AgentWorkflowError("This reply is too large for remote preview. Open its Agent tab.")
                    }
                    page.chat = chat
                    current.snapshot = page
                    return
                }
                if page.messages.count > 1 {
                    if forward {
                        page.messages.removeLast()
                    } else {
                        page.messages.removeFirst()
                    }
                    let kept = Set(page.messages.map(\.id))
                    page.textReferences?.removeAll { !kept.contains($0.messageID) }
                    current.snapshot = page
                    return
                }
                let oversizedIssue = "This reply exceeds the encrypted frame limit. Open the Agent tab to read it."
                if let only = page.messages.first, only.issue != oversizedIssue {
                    page.messages = [.init(
                        id: only.id,
                        text: AgentChatHistory.prefix(only.text, bytes: 256),
                        answer: nil,
                        pending: only.pending,
                        issue: oversizedIssue,
                        actions: [],
                        source: only.source,
                        completionTurn: only.completionTurn,
                        recovery: only.recovery,
                        delegationReports: nil,
                        isVerifiedBotReply: only.isVerifiedBotReply
                    )]
                    page.textReferences?.removeAll { $0.messageID == only.id }
                    current.snapshot = page
                    return
                }
                throw AgentWorkflowError("This reply is too large for remote preview. Open its Agent tab.")
            }
        )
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
                if result.stagedAttachmentData != nil {
                    result.stagedAttachmentData = nil
                    continue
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
                        actions: message.actions.filter { $0.id != "copy" },
                        isVerifiedBotReply: message.isVerifiedBotReply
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

    private func orbieChatMessageIDs(_ conversationID: String, orbiters overrideOrbiters: OrbiterService? = nil) throws -> [UUID] {
        if conversationID == OrbieChatWire.mainConversation {
            return orbie?.record?.messageIDs ?? []
        }
        guard let record = (overrideOrbiters ?? orbiters)?.record(forChatID: conversationID) else {
            throw AgentWorkflowError("This Orbiter is no longer available. Choose another conversation.")
        }
        return record.messageIDs
    }

    private func orbieChatInstance(_ conversationID: String, reply: AgentMessage? = nil, orbiters overrideOrbiters: OrbiterService? = nil) throws -> AgentWorkflowInstance? {
        if conversationID == OrbieChatWire.mainConversation {
            return orbie?.instance
        }
        guard let service = overrideOrbiters ?? orbiters, let record = service.record(forChatID: conversationID) else {
            throw AgentWorkflowError("This Orbiter is no longer available.")
        }
        if let reply {
            return service.sourceInstance(for: reply, in: record)
        }
        return service.currentInstance(record)
    }

    private func orbieChatMessage(_ conversationID: String, id: UUID, messages: AgentMessageService, orbiters overrideOrbiters: OrbiterService? = nil) async throws -> AgentMessage {
        guard try orbieChatMessageIDs(conversationID, orbiters: overrideOrbiters).contains(id), let message = try await messages.store.message(id) else {
            throw AgentWorkflowError("This reply does not belong to the selected conversation.")
        }
        return message
    }

    private func orbieChatSnapshot(_ conversationID: String, endingAt: UUID?, startingAt: UUID? = nil, hostID: UUID, messages: AgentMessageService, orbiters overrideOrbiters: OrbiterService? = nil) async throws -> OrbieChatSnapshot {
        let activeOrbiters = overrideOrbiters ?? orbiters
        if conversationID == OrbieChatWire.mainConversation, orbie == nil {
            throw AgentWorkflowError("Orbie is unavailable.")
        }
        if let orbie {
            await orbie.refresh(inspect: orbie.canRestore || orbie.isRestoring || (orbie.record?.creation != nil && !orbie.hasPendingMessage && orbie.availability != nil))
        }
        await activeOrbiters?.refresh(inspect: conversationID != OrbieChatWire.mainConversation)
        var state = OrbieChatSnapshot(hostID: hostID)
        state.conversationID = conversationID
        state.botVersion = activeOrbiters == nil ? nil : 1
        state.enabled = orbie?.record?.enabled ?? (overrideOrbiters != nil)
        state.conversations = [.init(id: OrbieChatWire.mainConversation, title: "Orbie")]
            + (activeOrbiters?.contacts.prefix(200).map { .init(id: $0.id, title: AgentWorkflowWire.boundedName($0.title), state: $0.bot?.effectiveState) } ?? [])
        if conversationID == OrbieChatWire.mainConversation, let orbie {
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
            guard let service = activeOrbiters, let record = service.record(forChatID: conversationID) else {
                throw AgentWorkflowError("This Orbiter is no longer available. Choose another conversation.")
            }
            state.conversationID = record.id
            state.redirectedFrom = record.id == conversationID ? nil : conversationID
            state.botRevision = record.bot?.revision
            state.previousConversationIDs = record.previousChatIDs
            state.title = AgentWorkflowWire.boundedName(record.title)
            state.creationID = record.creation?.id
            state.hasCreation = true
            state.instance = service.currentInstance(record)
            state.binding = record.binding
            state.directory = record.directory
            state.availability = service.availability(record)
            state.issue = service.issue ?? record.collectionIssue ?? record.scheduleIssue ?? orbieSessionPlacementIssue
            state.status = service.panelStatus(record).title
            state.isBusy = service.isBusy
            state.canRestore = state.instance == nil && record.agentID != nil && record.agentID.map { !service.restoringAgents.contains($0) } == true
            state.tabClosed = record.agentID.map { service.closedAgents.contains($0) } == true
        }
        if
            let instance = state.instance,
            roleBlockReason(conversationID: state.conversationID, orbiters: activeOrbiters) == nil,
            supportsWorkingModelSwitch(forPane: instance.paneID) {
            state.supportsWorkingModelSwitch = true
        }
        let ids = try orbieChatMessageIDs(conversationID, orbiters: activeOrbiters)
        let page: AgentMessagePage
        if let startingAt {
            guard let start = ids.firstIndex(of: startingAt) else { throw AgentWorkflowError("This history page is no longer available. Return to the latest messages.") }
            let end = min(ids.count, start + OrbieChatWire.pageSize)
            page = try await messages.store.page(ids, endingAt: ids[end - 1], limit: end - start)
        } else {
            page = try await messages.store.page(ids, endingAt: endingAt, limit: OrbieChatWire.pageSize)
        }
        let titles = Dictionary(uniqueKeysWithValues: (activeOrbiters?.agents ?? []).map { ($0.id, $0.title) })
        if state.botRevision != nil, let last = page.messages.last, ids.last == last.id {
            let source = try orbieChatInstance(conversationID, reply: last, orbiters: activeOrbiters)
            if source != state.instance {
                state.replyInstance = source
            }
        }
        let waitingForUser = activeOrbiters?.instances.filter { $0.readiness == .awaitingHuman } ?? []
        let policy = OrbiterSuggestionPolicy(index: activeOrbiters?.index, main: conversationID == OrbieChatWire.mainConversation)
        let base = state
        let work = Task.detached(priority: .userInitiated) {
            var result = base
            result.olderPageEndID = page.olderPageEndID
            result.messages = page.messages.map { message in
                let presented = AgentMessagePresentation.make(message, agentTitles: titles, offersGiveToOrbie: conversationID != OrbieChatWire.mainConversation, waitingForUser: waitingForUser, botPolicy: policy)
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
                        delegationReports: presented.delegationReports,
                        isVerifiedBotReply: presented.isVerifiedBotReply
                    )
                }
                return presented
            }
            return result
        }
        return try await withTaskCancellationHandler { try await work.value } onCancel: { work.cancel() }
    }
}
