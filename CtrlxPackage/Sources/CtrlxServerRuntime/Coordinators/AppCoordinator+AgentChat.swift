import CtrlxServerCore
import CtrlxServerWorkflows
import CodexPluginCore
import CtrlxCore
import CtrlxNetworking
import CtrlxPluginProtocol
import Dependencies
import Foundation

extension AppCoordinator {
    package func agentChatEndpoint(for pane: PaneState) -> AgentChatEndpoint? {
        guard let target = AgentChatEndpoint.target(pane: pane), let hostID = agentRuntimeCatalog?.hostID else { return nil }
        return .init(id: "local:\(hostID):\(target.workspacePane.serverID):\(target.workspacePane.paneID)", title: pane.customDescription ?? pane.windowName, workflowRoute: "local", pane: { [weak self] in self?.windowManager.paneStates[pane.paneId] }, acknowledge: { [weak self] completion in
            guard let self, let current = windowManager.paneStates[pane.paneId], completion.matches(current), windowManager.markRoomHandled(paneId: pane.paneId, completion: completion) else { return }
            Task {
                await connectedViewerManager?.pushSessionStateToAll()
                await broadcastBadgeDecreaseIfNeeded()
            }
        }, target: target, connected: { true }, supported: { true }, navigate: { [weak self] key, instance, selection, receivedAt in
            guard let self else { throw AgentWorkflowError("The Host is shutting down.") }
            try await AgentWorkflowInputGate.$receivedAt.withValue(receivedAt) {
                _ = try await handleAgentChat(.init(.navigate(key), target: target, expectedHostID: hostID, expectedInstance: instance, expectedNavigationSelection: selection))
            }
        }) { [weak self] request in
            guard let self else { throw AgentWorkflowError("The Host is shutting down.") }
            return try await handleAgentChat(request)
        }
    }

    package func handleAgentChat(_ request: ManageAgentChat, commandID: UUID = UUID(), senderKeyID: String = "00000000-0000-0000-0000-000000000000") async throws -> AgentChatResponse {
        let started = ContinuousClock.now
        guard request.version == AgentChatWire.version, let catalog = agentRuntimeCatalog, let messages = agentMessages else {
            throw AgentWorkflowError("Agent chat is still starting on this Host.")
        }
        guard
            request.expectedHostID == nil || request.expectedHostID == catalog.hostID,
            !request.operation.isMutation || request.expectedHostID == catalog.hostID else {
            throw AgentWorkflowError("The Host changed. Refresh before continuing.")
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = .withoutEscapingSlashes
        guard try encoder.encode(request).count <= request.maximumEncodedBytes else {
            throw AgentWorkflowError("The Agent chat request is too large.")
        }
        let current: AgentWorkflowInstance
        if case .navigate = request.operation {
            guard request.expectedNavigationSelection != nil else {
                throw AgentWorkflowError("Refresh Chat or update the Viewer before navigating. The navigation source was not provided.")
            }
            current = try await agentChatInstance(request.target, navigation: true)
        } else if request.operation.isMutation {
            current = try await agentChatInstance(request.target)
        } else {
            current = try await agentChatReadChecks.resolve(hostID: catalog.hostID, target: request.target) { [self] in
                try await inspectChatTarget(request.target, catalog: catalog)
            }
            try Task.checkCancellation()
            try validateChatTarget(request.target, instance: current)
        }
        let identified = ContinuousClock.now
        if let expected = request.expectedInstance {
            guard
                expected.matchesConversation(current) || expected.matchesBinding(current)
                || (expected.conversationID.isEmpty && expected.matchesProcess(current)) else {
                throw AgentWorkflowError("The Agent conversation changed. Open its current chat before continuing.")
            }
        }
        if request.operation.isMutation {
            guard let expected = request.expectedInstance, expected.matchesBinding(current), expected.workingDirectory == current.workingDirectory else {
                throw AgentWorkflowError("The Agent process or conversation changed. Refresh before sending.")
            }
        }
        var response = AgentChatResponse(hostID: catalog.hostID)
        switch request.operation {
        case let .navigate(key):
            guard let selection = request.expectedNavigationSelection else { throw AgentWorkflowError("The navigation source is missing.") }
            try await navigateAgentChat(key, instance: current, target: request.target, selection: selection)
            recordRoomUserInteraction(paneID: current.paneID, sessionID: current.workspacePane.sessionID)
            return response
        case let .stageAttachments(files):
            response.attachmentPaths = try await performChatStageAttachments(files, expected: current) { [self] in
                try await agentChatInstance(request.target)
            }
            recordRoomUserInteraction(paneID: current.paneID, sessionID: current.workspacePane.sessionID)
            return response
        case let .stagedAttachment(messageID, path):
            response.stagedAttachmentData = try await performChatReadStagedAttachment(
                messageID: messageID,
                path: path,
                current: current,
                target: request.target,
                catalog: catalog,
                messages: messages
            )
            return try await fitAgentChatResponse(response, commandID: commandID, senderKeyID: senderKeyID)
        case let .insertCommand(text):
            let terminal = try await inspectWorkflowInput(current)
            guard
                AgentQuickCommand.commands(for: current.pluginID).contains(where: { $0.text == text }),
                terminal.readiness == .ready, try await messages.availability(current.agentID) == nil else {
                throw AgentWorkflowError("Wait for an empty, ready Agent before inserting a native command.")
            }
            if let store = agentWorkflowStore, try await store.snapshot().runs.contains(where: { !$0.status.isTerminal && $0.instances.contains { $0.agentID == current.agentID } }) {
                throw AgentWorkflowError("Use this Agent's terminal to run commands while a Workflow is active.")
            }
            guard let gate = tmuxService.workflowInputGate else { throw AgentWorkflowError("The terminal input queue is not ready.") }
            try await gate.human(paneID: current.paneID) { @MainActor [self] in
                let claim = gate.claim(paneID: current.paneID)
                let live = try await inspectWorkflowInput(agentChatInstance(request.target))
                guard
                    live.matchesBinding(current), live.readiness == .ready,
                    try await messages.availability(live.agentID) == nil else {
                    throw AgentWorkflowError("The Agent input changed. Nothing was inserted.")
                }
                if let store = agentWorkflowStore, try await store.snapshot().runs.contains(where: { !$0.status.isTerminal && $0.instances.contains { $0.agentID == live.agentID } }) {
                    throw AgentWorkflowError("A Workflow now reserves this Agent. Nothing was inserted.")
                }
                @Dependency(AgentSessionIdentityClient.self) var identities
                _ = try await tmuxService.runWorkspaceCommand([["send-keys", "-t", current.paneID, "-l", "--", text + " "]], target: current.paneID, identity: current.workspacePane) { launch in
                    try gate.perform(claim) {
                        guard identities.runtimeID(String(current.processID)) == current.processRuntimeID else {
                            throw AgentWorkflowError("The Agent process changed. Nothing was inserted.")
                        }
                        try launch()
                    }
                }
            }
            recordRoomUserInteraction(paneID: current.paneID, sessionID: current.workspacePane.sessionID)
            return response
        case let .send(id, text):
            guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, text.utf8.count <= AgentChatWire.maximumInputBytes else {
                throw AgentWorkflowError("Enter a message no larger than 32 KB.")
            }
            let followUp = request.expectedInstance?.readiness == .busy && current.readiness == .busy
            if request.expectedParentMessageID != nil, !followUp {
                throw AgentWorkflowError("The previous message finished. Refresh before sending again.")
            }
            try await messages.sendChat(id: id, instance: current, text: text, followUp: followUp, expectedParentMessageID: followUp ? request.expectedParentMessageID : nil)
            if let saved = try await messages.store.message(id), saved.hasChatReceipt {
                response.acceptedMessageID = saved.id
                response.acceptedMessageFailed = saved.status == .failed || saved.status == .cancelled
                response.acceptedMessageStatus = saved.status
            }
        case let .receipt(id):
            if let saved = try await messages.store.message(id), saved.hasChatReceipt, saved.instance.matchesSavedReceiptTarget(current) {
                response.acceptedMessageID = saved.id
                response.acceptedMessageFailed = saved.status == .failed || saved.status == .cancelled
                response.acceptedMessageStatus = saved.status
            }
        case let .stopWaiting(pending):
            try await messages.stopWaiting(pending, for: current)
            let saved = try await messages.store.message(pending.id)
            response.acceptedMessageID = saved?.id
            response.acceptedMessageFailed = saved?.status == .failed || saved?.status == .cancelled
            response.acceptedMessageStatus = saved?.status
        case let .respond(requestID, value):
            try await performChatRespond(requestID: requestID, value: value, current: current)
        case .interrupt:
            try await performChatInterrupt(current: current)
        case let .models(refresh, selection, expectedSelection, runtimeID):
            guard let expected = request.expectedInstance, expected.matchesBinding(current) else {
                throw AgentWorkflowError("Refresh the Agent before choosing a model.")
            }
            if selection != nil {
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
            response.models = try await handleAgentModels(
                .init(
                    workspacePane: current.workspacePane,
                    runtimeID: runtimeID,
                    selection: selection,
                    expectedSelection: expectedSelection,
                    refresh: refresh,
                    expectedConversationID: targetConversationID
                ),
                paneID: current.paneID,
                expectedConversationID: targetConversationID
            )
        case .snapshot,
             .text: break
        }
        if request.operation.isMutation {
            recordRoomUserInteraction(paneID: current.paneID, sessionID: current.workspacePane.sessionID)
        }
        let query: ChatIndexRequest
        switch request.operation {
        case let .snapshot(cursor): query = .init(before: cursor)
        case let .text(reference, _): query = .init(detail: reference.messageID)
        case .respond where request.controlsOnly == true: query = .init()
        default:
            // A mutation or receipt is complete. A history failure cannot
            // make an accepted send look unconfirmed to an older Viewer.
            return try await fitAgentChatResponse(response, commandID: commandID, senderKeyID: senderKeyID)
        }
        var history = ChatIndexPage()
        if request.controlsOnly != true || query.detail != nil {
            do {
                history = try await agentChatMessages(current, request: query, knownPage: request.observesHistory == true ? request.knownHistoryPage : nil)
            } catch is CancellationError { throw CancellationError() }
            catch {
                history.issue = error.localizedDescription
                history.invalidAnchor = error is AgentChatSourceError || (error as? CocoaError)?.code == .fileReadNoSuchFile
                if query.before == nil {
                    history.messages = try await messages.store.pendingOrResending().filter { $0.instance.matchesConversation(current) || $0.instance.matchesBinding(current) }.map {
                        AgentMessagePresentation.make($0, agentTitles: [:], offersGiveToOrbie: false)
                    }
                }
            }
        } else if request.observesHistory == true {
            history.revision = agentChatIndex?.revision(for: current)
        }
        let historyRead = ContinuousClock.now
        let rows = history.messages
        let latest: AgentWorkflowInstance
        if request.operation.isMutation {
            latest = try await agentChatInstance(request.target)
        } else if request.controlsOnly == true, query.detail == nil {
            latest = current
        } else {
            // Re-authenticate after asynchronous I/O, independently of discovery.
            latest = try await inspectChatInput(inspectWorkflowInstance(current))
        }
        guard current.matchesBinding(latest), current.workingDirectory == latest.workingDirectory else {
            throw AgentWorkflowError("The Agent changed while loading its history. Refresh the conversation.")
        }
        if case let .text(reference, offset) = request.operation {
            response.text = try await Task.detached(priority: .userInitiated) {
                try AgentChatHistory.text(reference, offset: offset, messages: rows)
            }.value
        } else {
            response.snapshot = try await buildAgentChatSnapshot(
                hostID: catalog.hostID,
                latest: latest,
                history: history,
                observesHistory: request.observesHistory == true,
                includeHistoryPageID: request.observesHistory == true,
                includeNavigation: true,
                allowFollowUp: true,
                supportsFollowUpParent: request.supportsFollowUpParent == true
            )
        }
        if !request.operation.isMutation {
            try validateChatTarget(request.target, instance: latest)
        }
        if request.measureOpen == true, case .snapshot = request.operation {
            response.openTiming = .init(
                identifyMS: AgentChatHostTiming.milliseconds(identified - started),
                historyMS: AgentChatHostTiming.milliseconds(historyRead - identified),
                totalMS: AgentChatHostTiming.milliseconds(.now - started)
            )
        }
        return try await fitAgentChatResponse(response, commandID: commandID, senderKeyID: senderKeyID)
    }

    package func performChatStageAttachments(_ files: [DroppedFile], expected: AgentWorkflowInstance, reload: () async throws -> AgentWorkflowInstance) async throws -> [String] {
        let paths = try await chatAttachmentStore.stage(files)
        let latest = try await reload()
        guard latest.matchesBinding(expected), latest.workingDirectory == expected.workingDirectory else {
            throw AgentWorkflowError("The Agent changed while attaching files. Choose them again in its current chat.")
        }
        return paths
    }

    package func performChatReadStagedAttachment(
        messageID: UUID,
        path: String,
        current: AgentWorkflowInstance,
        target: AgentChatTarget,
        catalog: AgentRuntimeCatalog,
        messages: AgentMessageService
    ) async throws -> Data? {
        guard
            path.utf8.count <= 4_096,
            let parts = ChatStagedAttachmentParser.components(for: path),
            ChatStagedAttachmentParser.isImageFilename(parts.filename) else {
            return nil
        }
        var messageText: String?
        do {
            let history = try await agentChatMessages(current, request: .init(detail: messageID), knownPage: nil)
            if let row = history.messages.first(where: { $0.id == messageID }) {
                messageText = row.text
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            // Fall back to the local ledger for pending or unindexed messages in this conversation.
        }
        if
            messageText == nil,
            let saved = try await messages.store.message(messageID),
            saved.instance.matchesConversation(current) || saved.instance.matchesBinding(current) {
            messageText = saved.retryOf == nil ? saved.text : ""
        }
        guard
            let text = messageText,
            ChatStagedAttachmentParser.extractAttachments(from: text).contains(where: { $0.rawPath == path && $0.isImage }) else {
            return nil
        }
        let beforeRead = try await agentChatReadChecks.resolve(hostID: catalog.hostID, target: target) { [self] in
            try await inspectChatTarget(target, catalog: catalog)
        }
        try Task.checkCancellation()
        guard current.matchesBinding(beforeRead), current.workingDirectory == beforeRead.workingDirectory else {
            throw AgentWorkflowError("The Agent changed while loading an attachment preview. Refresh the conversation.")
        }
        try validateChatTarget(target, instance: beforeRead)
        @Dependency(AgentChatAttachmentStore.self) var attachments
        let data = try await attachments.readPreview(path)
        try Task.checkCancellation()
        // Final post-read authorization re-check (bypassing the short read cache) so binding or
        // conversation changes during file read/decode/downscale cannot return stale image bytes (P2-9).
        let afterRead = try await inspectChatTarget(target, catalog: catalog)
        try Task.checkCancellation()
        guard current.matchesBinding(afterRead), current.workingDirectory == afterRead.workingDirectory else {
            throw AgentWorkflowError("The Agent changed while loading an attachment preview. Refresh the conversation.")
        }
        try validateChatTarget(target, instance: afterRead)
        return data
    }

    package func performChatRespond(requestID: String, value: AgentResponse, current: AgentWorkflowInstance) async throws {
        if
            let session = windowManager.paneStates[current.paneID]?.agentSession,
            session.pluginID == current.pluginID,
            session.state.openForm == nil,
            session.pendingQuestionIDs?.contains(requestID) == true,
            case let .askUserQuestion(answers) = value {
            try await answerChatQuestion(current, requestID: requestID, answers: answers)
            return
        }
        guard
            let pane = windowManager.paneStates[current.paneID],
            let form = pane.agentSession?.state.openForm, form.requestID == requestID, AgentChatForm.accepts(value, for: form.request),
            pane.agentSession?.pluginID == current.pluginID else {
            throw AgentWorkflowError("This question or approval is no longer active. Refresh before answering.")
        }
        try PluginResponseContext(pluginID: current.pluginID, pane: pane, requestID: requestID, expectedWorkspacePane: current.workspacePane)
            .validate(pluginID: current.pluginID, paneID: current.paneID, pane: pane)
        try await deliverVerifiedPluginResponse(pluginID: current.pluginID, sessionID: current.paneID, requestID: requestID, response: value, expectedWorkspacePane: current.workspacePane)
    }

    package func performChatInterrupt(current: AgentWorkflowInstance) async throws {
        if let store = agentWorkflowStore, try await store.snapshot().runs.contains(where: { !$0.status.isTerminal && $0.instances.contains { $0.agentID == current.agentID } }) {
            throw AgentWorkflowError("Use the Workflow controls or its terminal to interrupt this Agent.")
        }
        guard current.readiness == .busy, windowManager.paneStates[current.paneID]?.agentSession?.state.openForm == nil else {
            throw AgentWorkflowError("The Agent is no longer working. Refresh before interrupting.")
        }
        @Dependency(AgentSessionIdentityClient.self) var identities
        try await tmuxService.sendKeys(current.paneID, keys: "Escape", expectedWorkspacePane: current.workspacePane) { launch in
            guard identities.runtimeID(String(current.processID)) == current.processRuntimeID else {
                throw AgentWorkflowError("The Agent process changed. Nothing was sent.")
            }
            try launch()
        }
    }

    package func buildAgentChatSnapshot(
        hostID: UUID,
        latest: AgentWorkflowInstance,
        history: ChatIndexPage,
        observesHistory: Bool,
        includeHistoryPageID: Bool,
        includeNavigation: Bool,
        roleBlock: String? = nil,
        isRoleSession: Bool = false,
        allowFollowUp: Bool = false,
        supportsFollowUpParent: Bool = false,
        messages overrideMessages: AgentMessageService? = nil
    ) async throws -> AgentChatSnapshot {
        guard let messages = overrideMessages ?? agentMessages else {
            throw AgentWorkflowError("Agent chat is still starting on this Host.")
        }
        let rows = history.messages
        let page = Array(rows.suffix(AgentChatWire.pageSize))
        let bounded = await Task.detached(priority: .userInitiated) {
            AgentChatHistory.bounded(page)
        }.value
        var snapshot = AgentChatSnapshot(hostID: hostID, instance: latest)
        snapshot.messages = bounded.messages
        snapshot.textReferences = bounded.references
        snapshot.olderPageBeforeID = history.hasEarlier || rows.count > page.count ? page.first?.id : nil
        if observesHistory {
            snapshot.historyPageID = includeHistoryPageID ? history.pageID : nil
            snapshot.historyUnchanged = includeHistoryPageID && history.unchanged ? true : nil
        }
        snapshot.historyIssue = history.issue
        snapshot.historyGeneration = history.generation
        snapshot.historyRevision = history.revision
        snapshot.historySyncing = history.syncing ? true : nil
        snapshot.historyInvalidated = history.invalidAnchor ? true : nil
        let following = (roleBlock == nil && allowFollowUp && canOfferChatFollowUp(latest)) ? latest : nil
        let input = try await messages.chatInputStatus(for: latest.agentID, following: following, supportsRoleFollowUp: supportsFollowUpParent)
        snapshot.pendingMessage = input.pending
        if !isRoleSession {
            snapshot.messages = snapshot.messages.map { message in
                let canStop = snapshot.pendingMessage?.id == message.id || message.recovery?.phase == .resending
                var actions = message.actions
                if canStop {
                    if !actions.contains(where: { $0.id == "stop" }) {
                        actions.append(.init(id: "stop", title: "Stop Waiting"))
                    }
                } else {
                    actions.removeAll { $0.id == "stop" }
                }
                guard actions != message.actions else { return message }
                return RichChatMessage(
                    id: message.id,
                    text: message.text,
                    answer: message.answer,
                    answerSegmentStarts: message.answerSegmentStarts,
                    activity: message.activity,
                    pending: message.pending,
                    issue: message.issue,
                    actions: actions,
                    activityIDs: message.activityIDs,
                    source: message.source,
                    completionTurn: message.completionTurn,
                    recovery: message.recovery,
                    delegationReports: message.delegationReports,
                    isVerifiedBotReply: message.isVerifiedBotReply
                )
            }
        }
        snapshot.inputIssue = roleBlock ?? input.issue ?? latest.inputIssue ?? latest.capabilityIssue
        if snapshot.pendingMessage == nil, snapshot.inputIssue == nil {
            if following != nil {
                snapshot.canSendWhileBusy = true
                snapshot.followUpParentID = input.followUpParentID
            } else if latest.readiness != .ready {
                snapshot.inputIssue = "The Agent is working, waiting for input, or has a terminal draft. Your chat draft is kept."
            }
        }
        if let store = agentWorkflowStore {
            snapshot.workflowID = try await store.snapshot().runs.first { !$0.status.isTerminal && $0.instances.contains { $0.agentID == latest.agentID } }?.id
        }
        if roleBlock == nil, supportsWorkingModelSwitch(forPane: latest.paneID) {
            snapshot.supportsWorkingModelSwitch = true
        }
        snapshot.supportsStagedAttachmentPreview = true
        if includeNavigation, snapshot.workflowID == nil, agentWorkflowStore != nil, tmuxService.workflowInputGate != nil {
            if let navigation = try? await navigationCapture(latest) {
                snapshot.canNavigate = true
                snapshot.navigationSelection = navigation.selection
            } else {
                snapshot.canNavigate = false
            }
        } else {
            snapshot.canNavigate = false
        }
        if let form = windowManager.paneStates[latest.paneID]?.agentSession?.state.openForm {
            snapshot.form = .init(requestID: form.requestID, request: form.request)
        }
        snapshot.pendingQuestionCount = windowManager.paneStates[latest.paneID]?.agentSession?.pendingQuestionIDs?.count ?? 0
        if let core = pluginRegistry?.core(latest.pluginID) as? any PluginQuestionAnswering {
            snapshot.questionForms = await core.chatQuestions(requestIDs: windowManager.paneStates[latest.paneID]?.agentSession?.pendingQuestionIDs ?? [])
        }
        snapshot.fileContext = windowManager.paneStates[latest.paneID].flatMap(RepositoryFileContext.init(pane:))
        return snapshot
    }

    package func canOfferChatFollowUp(_ instance: AgentWorkflowInstance) -> Bool {
        guard
            instance.readiness == .busy, !instance.conversationID.isEmpty, instance.capabilityIssue == nil,
            let pane = windowManager.paneStates[instance.paneID], let session = pane.agentSession,
            session.state.isActiveWorking, !session.needsHumanResponse else { return false }
        if instance.pluginID == "codex" {
            return instance.inputIssue == nil
        }
        guard pane.editorSession == nil else { return false }
        return recoveredWorkspaceDrafts.localDrafts(paneID: instance.paneID).isEmpty
    }

    private func navigationConversation(_ instance: AgentWorkflowInstance) async throws -> AgentChatNavigationSelection {
        guard CodexProcessSessionReader.supports(pluginID: instance.pluginID) else { return .terminal }
        @Dependency(AgentSessionIdentityClient.self) var identities
        let pid = String(instance.processID)
        guard identities.runtimeID(pid) == instance.processRuntimeID else { throw AgentWorkflowInspectionUnavailable() }
        let initial = instance.conversationID.isEmpty && AgentWorkflowBridgeEvidence.createsConversationOnFirstInput(pluginID: instance.pluginID)
        let selection: AgentChatNavigationSelection
        let selectedID: String
        @Dependency(CodexNativeChatClient.self) var native
        if instance.pluginID == "codex", let binding = await native.binding(instance.processID, instance.processRuntimeID) {
            guard binding.runtimeID == instance.processRuntimeID else { throw AgentWorkflowInspectionUnavailable() }
            selectedID = binding.conversationID ?? ""
            selection = .native(serverPID: binding.serverPID, runtimeID: binding.serverRuntimeID, conversationID: binding.conversationID)
        } else {
            guard let current = await identities.codexNavigationSessionID(pid, instance.processRuntimeID) else {
                throw AgentWorkflowError("The current Agent conversation is ambiguous or unavailable. Refresh before navigating.")
            }
            selectedID = current
            selection = .writer(current)
        }
        guard
            identities.runtimeID(pid) == instance.processRuntimeID,
            initial || (!selectedID.isEmpty && selectedID == instance.conversationID) else {
            throw AgentWorkflowError("The Agent conversation changed. Refresh before navigating.")
        }
        return selection
    }

    private func navigationCapture(_ instance: AgentWorkflowInstance, expected: AgentChatNavigationSelection? = nil) async throws -> (capture: AgentWorkflowTerminalCapture, selection: AgentChatNavigationSelection) {
        guard instance.capabilityIssue == nil, let provider = pluginRegistry?.core(instance.pluginID) as? any AgentWorkflowProviding else { throw AgentWorkflowError("Agent navigation is unavailable.") }
        let capture = try await tmuxService.captureAgentTerminal(paneID: instance.paneID, identity: instance.workspacePane)
        let readiness = AgentWorkflowComposerInspection.inspect(capture, composer: provider.workflowComposer, forNavigation: true).readiness
        guard readiness == .ready || readiness == .draft else { throw AgentWorkflowError("The Agent input could not be verified for navigation.") }
        let selected = try await navigationConversation(instance)
        if let expected, selected != expected {
            throw AgentWorkflowError("The Agent conversation changed while navigation was queued. Nothing was sent.")
        }
        return (capture, selected)
    }

    private func navigateAgentChat(_ key: TmuxKey, instance: AgentWorkflowInstance, target: AgentChatTarget, selection: AgentChatNavigationSelection) async throws {
        guard
            key == .up || key == .down, tmuxService.workflowInputGate != nil,
            let store = agentWorkflowStore else { throw AgentWorkflowError("Agent navigation is not ready.") }
        _ = try await store.snapshot()
        guard try await navigationConversation(instance) == selection else {
            throw AgentWorkflowError("The Agent selection changed after the navigation controls were shown. Nothing was sent.")
        }
        @Dependency(CodexNativeChatClient.self) var native
        try await tmuxService.sendChatNavigation(key, instance: instance, verify: { [self] in
            let live = try await agentChatInstance(target, navigation: true)
            guard
                live.matchesBinding(instance), live.workingDirectory == instance.workingDirectory else { throw AgentWorkflowError("The Agent input changed. Refresh before navigating.") }
            return try await navigationCapture(live, expected: selection).capture
        }, launch: { [weak self] launch in
            @Dependency(AgentSessionIdentityClient.self) var identity
            guard
                let self, windowManager.currentAgentBinding(forPane: instance.paneID)?.matches(instance) == true,
                identity.runtimeID(String(instance.processID)) == instance.processRuntimeID,
                (windowManager.paneStates[instance.paneID]?.claudeSessionID ?? "") == instance.conversationID else {
                throw AgentWorkflowError("The Agent process or conversation changed. Refresh before continuing.")
            }
            switch selection {
            case let .native(serverPID, runtimeID, conversationID):
                guard
                    let current = native.bindingAtLaunch(instance.processID, instance.processRuntimeID),
                    current.runtimeID == instance.processRuntimeID,
                    current.serverPID == serverPID, current.serverRuntimeID == runtimeID,
                    current.conversationID == conversationID else {
                    throw AgentWorkflowError("Codex changed conversations before navigation. Nothing was sent.")
                }
            case let .writer(conversationID):
                guard
                    identity.codexNavigationSessionIDAtLaunch(String(instance.processID), instance.processRuntimeID) == conversationID,
                    instance.pluginID != "codex" || native.bindingAtLaunch(instance.processID, instance.processRuntimeID) == nil else {
                    throw AgentWorkflowError("The current Agent conversation changed or became ambiguous. Nothing was sent.")
                }
            case .terminal: break
            }
            try launch()
        })
    }

    /// Native Chat has no relationship to the Terminal's composer or cursor.
    package func inspectChatInput(_ instance: AgentWorkflowInstance) async throws -> AgentWorkflowInstance {
        guard instance.pluginID == "codex" else { return try await inspectWorkflowReadiness(instance) }
        var live = instance
        guard live.capabilityIssue == nil else { return live }
        @Dependency(CodexNativeChatClient.self) var native
        guard let binding = await native.binding(live.processID, live.processRuntimeID) else {
            live.readiness = .unavailable
            live.inputIssue = "This Codex session has no verified native Chat channel. Check its startup diagnostics in Terminal for missing protocol capabilities or unsupported launch options. Your terminal draft is kept."
            return live
        }
        guard let selected = binding.conversationID, live.conversationID.isEmpty || selected == live.conversationID else {
            live.readiness = .unavailable
            live.inputIssue = "Codex is switching conversations. Refresh Chat after it is ready. Your drafts are kept."
            return live
        }
        guard let session = windowManager.paneStates[live.paneID]?.agentSession else { throw AgentWorkflowInspectionUnavailable() }
        live.inputIssue = nil
        live.readiness = session.needsHumanResponse ? .awaitingHuman : session.state.isActiveWorking ? .busy : .ready
        return live
    }

    /// Intentionally validates against durable `claudeSessionID` (matching
    /// `AgentWorkflowInstance.conversationID`, independent of `agentControlTarget`).
    private func validateChatTarget(_ target: AgentChatTarget, instance: AgentWorkflowInstance) throws {
        let pane = try AgentChatReadChecks.pane(for: target, hostID: instance.hostID, in: Array(windowManager.paneStates.values))
        guard
            (pane.claudeSessionID ?? "") == instance.conversationID,
            windowManager.currentAgentBinding(forPane: pane.paneId)?.matches(instance) == true else {
            throw AgentWorkflowError("The Agent changed while loading its history. Refresh the conversation.")
        }
    }

    /// Resolve this pane from the current workspace. Only the selected process
    /// needs fresh tmux, native identity, capability and input checks.
    package func inspectChatTarget(_ target: AgentChatTarget, catalog: AgentRuntimeCatalog) async throws -> AgentWorkflowInstance {
        let pane = try AgentChatReadChecks.pane(for: target, hostID: catalog.hostID, in: Array(windowManager.paneStates.values))
        guard
            let binding = windowManager.currentAgentBinding(forPane: pane.paneId),
            let pid = Int32(binding.processID), pid > 1, !binding.runtimeID.isEmpty else {
            throw AgentWorkflowInspectionUnavailable()
        }
        let known = try await catalog.snapshot().first { binding.matches($0) }
        let conversation = pane.claudeSessionID ?? ""
        guard !conversation.isEmpty || (AgentWorkflowBridgeEvidence.createsConversationOnFirstInput(pluginID: binding.pluginID) && known?.conversationID.isEmpty != false) else {
            throw AgentWorkflowInspectionUnavailable()
        }
        let candidate = AgentWorkflowInstance(
            id: known?.id ?? UUID(), hostID: catalog.hostID, pluginID: binding.pluginID,
            processID: pid, processRuntimeID: binding.runtimeID, workspacePane: binding.workspacePane,
            paneID: pane.paneId, conversationID: conversation, displayName: "\(pane.sessionName) · \(pane.windowName)",
            workingDirectory: pane.currentPath ?? "", capabilities: nil, readiness: .unavailable
        )
        return try await inspectChatInput(inspectWorkflowInstance(candidate))
    }

    package func agentChatInstance(_ target: AgentChatTarget, navigation: Bool = false) async throws -> AgentWorkflowInstance {
        guard
            AgentChatWire.engineIDs.contains(target.pluginID), let catalog = agentRuntimeCatalog,
            let candidate = try await catalog.snapshot(refresh: true).first(where: {
                $0.pluginID == target.pluginID && $0.workspacePane.isSamePane(as: target.workspacePane)
            }), target.conversationID == nil || candidate.conversationID == target.conversationID else {
            throw AgentWorkflowError("The selected Agent conversation is unavailable or changed.")
        }
        let verified = try await inspectWorkflowInstance(candidate)
        if navigation {
            return verified
        }
        return try await inspectChatInput(verified)
    }

    package func agentChatMessages(
        _ current: AgentWorkflowInstance,
        request: ChatIndexRequest,
        knownPage: UUID? = nil,
        appendPendingReceipts: Bool = true,
        onLedgerMatch: ((RichChatMessage, AgentMessage) -> RichChatMessage)? = nil,
        onPendingReceipt: ((AgentMessage) -> RichChatMessage)? = nil,
        messages overrideMessages: AgentMessageService? = nil
    ) async throws -> ChatIndexPage {
        guard let core = pluginRegistry?.core(current.pluginID) as? any AgentContextExporting, let messages = overrideMessages ?? agentMessages else {
            throw AgentWorkflowError("This Agent does not provide native chat history.")
        }
        let completion = windowManager.paneStates[current.paneID]?.agentSession?.completionTurn
        var page = ChatIndexPage()
        var legacyBindings: [AgentChatHistory.Snapshot.MessageBinding]?
        let disabled = ProcessInfo.processInfo.environment["CTRLX_CHAT_LEGACY_PLUGINS"]?.split(separator: ",").contains(Substring(current.pluginID)) == true
        let indexed = !disabled && agentChatIndex != nil && core is any AgentChatHistoryProviding
        if !current.conversationID.isEmpty {
            @Dependency(WorkspaceAgentProcessClient.self) var processes
            let invocation = try await processes.invocation(String(current.processID), current.processRuntimeID)
            if indexed, let index = agentChatIndex, let provider = core as? any AgentChatHistoryProviding {
                var query = request
                query.ledgerRevision = await messages.store.chatRevision(for: current.agentID)
                if let id = query.before ?? query.detail, let saved = try await messages.store.message(id), saved.instance.matchesConversation(current) {
                    query.prompt = saved.prompt.trimmingCharacters(in: .whitespacesAndNewlines)
                }
                page = try await index.page(query, instance: current, completion: completion) {
                    do { return try await provider.chatSource(sessionID: current.conversationID, invocation: invocation) }
                    catch is CancellationError { throw CancellationError() }
                    catch { throw AgentChatSourceError.identity }
                }
                if query.detail == nil, page.omitIfKnown(knownPage) {
                    return page
                }
            } else {
                let history = try await agentChatHistory.snapshot(for: current, completion: completion) {
                    try await core.exportChatHistory(sessionID: current.conversationID, projectPath: current.workingDirectory, invocation: invocation)
                }
                page.messages = history.messages
                page.inputDates = history.inputDates
                legacyBindings = history.bindings
                if history.omittedAtSource > 0 {
                    page.issue = "Some native records are unavailable or truncated. Open the terminal for the current view."
                }
            }
        }
        var result = page.messages
        try Task.checkCancellation()
        for binding in legacyBindings ?? AgentChatHistory.bindings(in: result) {
            let index = binding.index
            let row = result[index]
            guard
                let saved = try await messages.store.messageWithReports(binding.id),
                saved.instance.matchesConversation(current), saved.prompt.trimmingCharacters(in: .whitespacesAndNewlines) == row.text else { continue }
            page.inputDates[saved.id] = page.inputDates[row.id] ?? saved.createdAt
            if let onLedgerMatch {
                result[index] = onLedgerMatch(row, saved)
            } else {
                var actions = row.actions
                if [.failed, .succeeded].contains(saved.status), saved.recovery?.phase == .resending, !actions.contains(where: { $0.id == "stop" }) {
                    actions.append(.init(id: "stop", title: "Stop Waiting"))
                }
                result[index] = .init(
                    id: saved.id, text: saved.retryOf == nil ? saved.text : "",
                    answer: row.answer ?? saved.answer, answerSegmentStarts: row.answerSegmentStarts,
                    activity: row.activity, pending: saved.isPending, issue: saved.issue ?? row.issue,
                    actions: actions, activityIDs: row.activityIDs, source: .init(current),
                    completionTurn: saved.completionTurn, recovery: saved.recovery,
                    delegationReports: saved.delegationReports.isEmpty ? nil : saved.delegationReports.map(\.text)
                )
            }
        }
        if !indexed, let cursor = request.before {
            guard let end = result.firstIndex(where: { $0.id == cursor }) else { throw AgentChatSourceError.identity }
            result = Array(result.prefix(end))
        }
        if appendPendingReceipts, request.before == nil {
            for pending in try await messages.store.pendingOrResending() where pending.instance.matchesConversation(current) || pending.instance.matchesBinding(current) {
                guard !result.contains(where: { $0.id == pending.id }) else { continue }
                let enriched = (try? await messages.store.messageWithReports(pending.id)) ?? pending
                if let onPendingReceipt {
                    result.append(onPendingReceipt(enriched))
                } else {
                    result.append(AgentMessagePresentation.make(enriched, agentTitles: [:], offersGiveToOrbie: false))
                }
            }
        }
        page.messages = result
        return page
    }

    package nonisolated static func fitEncryptedChatResponse<T: Sendable>(
        _ initial: T,
        limit: Int = RelayPayloadLimits.maxWebSocketFrameBytes,
        commandID: UUID,
        senderKeyID: String,
        beforeMeasure: @escaping @Sendable (inout T) -> Void = { _ in },
        envelope: @escaping @Sendable (UUID, T) -> CommandResponseMessage,
        trim: @escaping @Sendable (inout T) throws -> Void
    ) async throws -> T {
        let work = Task.detached(priority: .userInitiated) {
            var result = initial
            while true {
                try Task.checkCancellation()
                beforeMeasure(&result)
                let bytes = try RelayPayloadLimits.encryptedFrameBytes(.commandResponse(envelope(commandID, result)), senderKeyID: senderKeyID)
                if bytes <= limit {
                    return result
                }
                try trim(&result)
            }
        }
        return try await withTaskCancellationHandler { try await work.value } onCancel: { work.cancel() }
    }

    package nonisolated static func trimAgentChatSnapshot(_ page: inout AgentChatSnapshot, replaceOversizedSingle: Bool) -> Bool {
        if page.messages.count > 1 {
            page.historyPageID = nil
            page.messages.removeFirst()
            page.olderPageBeforeID = page.messages.first?.id
            let ids = Set(page.messages.map(\.id))
            page.textReferences.removeAll { !ids.contains($0.messageID) }
            return true
        }
        if page.questionForms?.isEmpty == false {
            page.questionForms = nil
            page.inputIssue = "Open the terminal to answer these large questions."
            return true
        }
        if page.form != nil {
            page.form = nil
            page.inputIssue = "Open the terminal to answer this large question or approval."
            return true
        }
        let oversizedIssue = "This message exceeds the encrypted frame limit. Open the Agent tab to read it."
        if replaceOversizedSingle, let only = page.messages.first, only.issue != oversizedIssue {
            page.historyPageID = nil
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
                delegationReports: nil
            )]
            page.textReferences.removeAll { $0.messageID == only.id }
            return true
        }
        return false
    }

    private func fitAgentChatResponse(_ response: AgentChatResponse, commandID: UUID, senderKeyID: String) async throws -> AgentChatResponse {
        try await Self.fitEncryptedChatResponse(
            response,
            commandID: commandID,
            senderKeyID: senderKeyID,
            envelope: { CommandResponseMessage(commandId: $0, success: true, agentChat: $1) },
            trim: { current in
                if current.stagedAttachmentData != nil {
                    current.stagedAttachmentData = nil
                    return
                }
                guard var page = current.snapshot else { throw AgentWorkflowError("This Agent chat response exceeds the transport limit.") }
                guard Self.trimAgentChatSnapshot(&page, replaceOversizedSingle: false) else {
                    throw AgentWorkflowError("This Agent message exceeds the transport limit. Open the terminal to view it.")
                }
                current.snapshot = page
            }
        )
    }
}
