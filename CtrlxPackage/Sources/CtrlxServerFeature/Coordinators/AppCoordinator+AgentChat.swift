import CodexPluginCore
import CtrlxCommon
import CtrlxNetworking
import CtrlxPluginProtocol
import Dependencies
import Foundation

extension AppCoordinator {
    func agentChatEndpoint(for pane: PaneState) -> AgentChatEndpoint? {
        guard let target = AgentChatEndpoint.target(pane: pane), let hostID = agentRuntimeCatalog?.hostID else { return nil }
        return .init(id: "local:\(hostID):\(target.workspacePane.serverID):\(target.workspacePane.paneID)", title: pane.customDescription ?? pane.windowName, workflowRoute: "local", pane: { [weak self] in self?.windowManager.paneStates[pane.paneId] }, acknowledge: { [weak self] completion in
            guard let self, let current = windowManager.paneStates[pane.paneId], completion.matches(current), windowManager.markRoomHandled(paneId: pane.paneId, completion: completion) else { return }
            Task {
                await connectedViewerManager?.pushSessionStateToAll()
                await broadcastBadgeDecreaseIfNeeded()
            }
        }, target: target, connected: { true }, supported: { true }) { [weak self] request in
            guard let self else { throw AgentWorkflowError("The Host is shutting down.") }
            return try await handleAgentChat(request)
        }
    }

    func handleAgentChat(_ request: ManageAgentChat, commandID: UUID = UUID(), senderKeyID: String = "00000000-0000-0000-0000-000000000000") async throws -> AgentChatResponse {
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
        if request.operation.isMutation {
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
        case let .stageAttachments(files):
            @Dependency(AgentChatAttachmentStore.self) var attachments
            response.attachmentPaths = try await attachments.stage(files)
            let latest = try await agentChatInstance(request.target)
            guard latest.matchesBinding(current) else { throw AgentWorkflowError("The Agent changed while attaching files. Choose them again in its current chat.") }
            return response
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
            return response
        case let .send(id, text):
            guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, text.utf8.count <= AgentChatWire.maximumInputBytes else {
                throw AgentWorkflowError("Enter a message no larger than 32 KB.")
            }
            let followUp = request.expectedInstance?.readiness == .busy && current.readiness == .busy
            try await messages.sendChat(id: id, instance: current, text: text, followUp: followUp)
            if let saved = try await messages.store.message(id), saved.hasChatReceipt {
                response.acceptedMessageID = saved.id
                response.acceptedMessageFailed = saved.status == .failed || saved.status == .cancelled
            }
        case let .receipt(id):
            if let saved = try await messages.store.message(id), saved.hasChatReceipt, saved.instance.matchesConversation(current) || saved.instance.matchesBinding(current) {
                response.acceptedMessageID = saved.id
                response.acceptedMessageFailed = saved.status == .failed || saved.status == .cancelled
            }
        case let .stopWaiting(pending):
            try await messages.stopWaiting(pending, for: current)
            let saved = try await messages.store.message(pending.id)
            response.acceptedMessageID = saved?.id
            response.acceptedMessageFailed = saved?.status == .failed || saved?.status == .cancelled
        case let .respond(requestID, value):
            if
                windowManager.paneStates[current.paneID]?.agentSession?.pendingQuestionIDs?.contains(requestID) == true,
                case let .askUserQuestion(answers) = value {
                try await answerChatQuestion(current, requestID: requestID, answers: answers)
                break
            }
            guard
                let pane = windowManager.paneStates[current.paneID],
                let form = pane.agentSession?.state.openForm, form.requestID == requestID, AgentChatForm.accepts(value, for: form.request),
                pane.agentSession?.pluginID == current.pluginID else {
                throw AgentWorkflowError("This question or approval is no longer active. Refresh before answering.")
            }
            try PluginResponseContext(pluginID: current.pluginID, pane: pane, requestID: requestID, expectedWorkspacePane: current.workspacePane)
                .validate(pluginID: current.pluginID, paneID: current.paneID, pane: pane)
            await deliverPluginResponse(pluginID: current.pluginID, sessionID: current.paneID, requestID: requestID, response: value, expectedWorkspacePane: current.workspacePane)
        case .interrupt:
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
        case let .models(refresh, selection, expectedSelection, runtimeID):
            guard let expected = request.expectedInstance, expected.matchesBinding(current) else {
                throw AgentWorkflowError("Refresh the Agent before choosing a model.")
            }
            if selection != nil, let issue = try await messages.availability(current.agentID) {
                throw AgentWorkflowError(issue)
            }
            response.models = try await handleAgentModels(.init(workspacePane: current.workspacePane, runtimeID: runtimeID, selection: selection, expectedSelection: expectedSelection, refresh: refresh), paneID: current.paneID, expectedConversationID: current.conversationID)
        case .snapshot,
             .text: break
        }
        let query: ChatIndexRequest
        switch request.operation {
        case let .snapshot(cursor): query = .init(before: cursor)
        case let .text(reference, _): query = .init(detail: reference.messageID)
        case .respond where request.controlsOnly == true: query = .init()
        default:
            // A mutation or receipt is complete. A history failure cannot
            // make an accepted send look unconfirmed to an older Viewer.
            return try fitAgentChatResponse(response, commandID: commandID, senderKeyID: senderKeyID)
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
                    history.messages = try await messages.store.pending().filter { $0.instance.matchesConversation(current) || $0.instance.matchesBinding(current) }.map {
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
            let page = Array(rows.suffix(AgentChatWire.pageSize))
            let bounded = await Task.detached(priority: .userInitiated) {
                AgentChatHistory.bounded(page)
            }.value
            var snapshot = AgentChatSnapshot(hostID: catalog.hostID, instance: latest)
            snapshot.messages = bounded.messages
            snapshot.textReferences = bounded.references
            snapshot.olderPageBeforeID = history.hasEarlier || rows.count > page.count ? page.first?.id : nil
            if request.observesHistory == true {
                snapshot.historyPageID = history.pageID
                snapshot.historyUnchanged = history.unchanged ? true : nil
            }
            snapshot.historyIssue = history.issue
            snapshot.historyGeneration = history.generation
            snapshot.historyRevision = history.revision
            snapshot.historySyncing = history.syncing ? true : nil
            snapshot.historyInvalidated = history.invalidAnchor ? true : nil
            let following = canOfferChatFollowUp(latest) ? latest : nil
            let input = try await messages.chatInputStatus(for: latest.agentID, following: following)
            snapshot.pendingMessage = input.pending
            snapshot.inputIssue = input.issue ?? latest.inputIssue ?? latest.capabilityIssue
            if snapshot.pendingMessage == nil, snapshot.inputIssue == nil {
                if following != nil {
                    snapshot.canSendWhileBusy = true
                } else if latest.readiness != .ready {
                    snapshot.inputIssue = "The Agent is working, waiting for input, or has a terminal draft. Your chat draft is kept."
                }
            }
            if let store = agentWorkflowStore {
                snapshot.workflowID = try await store.snapshot().runs.first { !$0.status.isTerminal && $0.instances.contains { $0.agentID == latest.agentID } }?.id
            }
            if let form = windowManager.paneStates[latest.paneID]?.agentSession?.state.openForm {
                snapshot.form = .init(requestID: form.requestID, request: form.request)
            }
            snapshot.pendingQuestionCount = windowManager.paneStates[latest.paneID]?.agentSession?.pendingQuestionIDs?.count ?? 0
            if let core = pluginRegistry?.core(latest.pluginID) as? any PluginQuestionAnswering {
                snapshot.questionForms = await core.chatQuestions(requestIDs: windowManager.paneStates[latest.paneID]?.agentSession?.pendingQuestionIDs ?? [])
            }
            snapshot.fileContext = windowManager.paneStates[latest.paneID].flatMap(RepositoryFileContext.init(pane:))
            response.snapshot = snapshot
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
        return try fitAgentChatResponse(response, commandID: commandID, senderKeyID: senderKeyID)
    }

    func canOfferChatFollowUp(_ instance: AgentWorkflowInstance) -> Bool {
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

    /// Native Chat has no relationship to the Terminal's composer or cursor.
    func inspectChatInput(_ instance: AgentWorkflowInstance) async throws -> AgentWorkflowInstance {
        guard instance.pluginID == "codex" else { return try await inspectWorkflowReadiness(instance) }
        var live = instance
        guard live.capabilityIssue == nil else { return live }
        @Dependency(CodexNativeChatClient.self) var native
        guard let binding = await native.binding(live.processID, live.processRuntimeID) else {
            live.readiness = .unavailable
            live.inputIssue = "This Codex session does not support independent Chat input. Start a new supported Codex session from CtrlX. Your terminal draft is kept."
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
    private func inspectChatTarget(_ target: AgentChatTarget, catalog: AgentRuntimeCatalog) async throws -> AgentWorkflowInstance {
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

    func agentChatInstance(_ target: AgentChatTarget) async throws -> AgentWorkflowInstance {
        guard
            AgentChatWire.engineIDs.contains(target.pluginID), let catalog = agentRuntimeCatalog,
            let candidate = try await catalog.snapshot(refresh: true).first(where: {
                $0.pluginID == target.pluginID && $0.workspacePane.isSamePane(as: target.workspacePane)
            }), target.conversationID == nil || candidate.conversationID == target.conversationID else {
            throw AgentWorkflowError("The selected Agent conversation is unavailable or changed.")
        }
        return try await inspectChatInput(inspectWorkflowInstance(candidate))
    }

    func agentChatMessages(_ current: AgentWorkflowInstance, request: ChatIndexRequest, knownPage: UUID? = nil, appendPendingReceipts: Bool = true) async throws -> ChatIndexPage {
        guard let core = pluginRegistry?.core(current.pluginID) as? any AgentContextExporting, let messages = agentMessages else {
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
                let saved = try await messages.store.message(binding.id),
                saved.instance.matchesConversation(current), saved.prompt.trimmingCharacters(in: .whitespacesAndNewlines) == row.text else { continue }
            page.inputDates[saved.id] = page.inputDates[row.id] ?? saved.createdAt
            result[index] = .init(
                id: saved.id, text: saved.retryOf == nil ? saved.text : "",
                answer: row.answer ?? saved.answer, answerSegmentStarts: row.answerSegmentStarts,
                activity: row.activity, pending: saved.isPending, issue: saved.issue ?? row.issue,
                actions: row.actions, activityIDs: row.activityIDs, source: .init(current),
                completionTurn: saved.completionTurn, recovery: saved.recovery
            )
        }
        if !indexed, let cursor = request.before {
            guard let end = result.firstIndex(where: { $0.id == cursor }) else { throw AgentChatSourceError.identity }
            result = Array(result.prefix(end))
        }
        if appendPendingReceipts, request.before == nil {
            for pending in try await messages.store.pending() where pending.instance.matchesConversation(current) || pending.instance.matchesBinding(current) {
                guard !result.contains(where: { $0.id == pending.id }) else { continue }
                result.append(AgentMessagePresentation.make(pending, agentTitles: [:], offersGiveToOrbie: false))
            }
        }
        page.messages = result
        return page
    }

    private func fitAgentChatResponse(_ response: AgentChatResponse, commandID: UUID, senderKeyID: String) throws -> AgentChatResponse {
        var response = response
        while try RelayPayloadLimits.encryptedFrameBytes(.commandResponse(.init(commandId: commandID, success: true, agentChat: response)), senderKeyID: senderKeyID) > RelayPayloadLimits.maxWebSocketFrameBytes {
            guard var page = response.snapshot else { throw AgentWorkflowError("This Agent chat response exceeds the transport limit.") }
            if page.messages.count > 1 {
                page.historyPageID = nil
                page.messages.removeFirst()
                page.olderPageBeforeID = page.messages.first?.id
                let ids = Set(page.messages.map(\.id))
                page.textReferences.removeAll { !ids.contains($0.messageID) }
            } else if page.questionForms?.isEmpty == false {
                page.questionForms = nil
                page.inputIssue = "Open the terminal to answer these large questions."
            } else if page.form != nil {
                page.form = nil
                page.inputIssue = "Open the terminal to answer this large question or approval."
            } else {
                throw AgentWorkflowError("This Agent message exceeds the transport limit. Open the terminal to view it.")
            }
            response.snapshot = page
        }
        return response
    }
}
