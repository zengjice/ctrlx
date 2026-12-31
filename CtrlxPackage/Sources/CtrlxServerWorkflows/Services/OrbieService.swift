import CtrlxServerCore
import CtrlxNetworking
import Foundation
import Observation

@MainActor
@Observable
final package class OrbieService {
    package private(set) var record: OrbieRecord?
    package private(set) var instance: AgentWorkflowInstance?
    package private(set) var messages: [AgentMessage] = []
    package private(set) var historyPage = AgentMessagePage()
    package private(set) var isBusy = false
    package private(set) var isRefreshing = false
    package private(set) var isRestoring = false
    private var operationIssue: String?
    private var refreshIssue: String?
    package private(set) var issue: String? {
        get { operationIssue ?? refreshIssue }
        set {
            operationIssue = newValue
            if newValue == nil {
                refreshIssue = nil
            }
        }
    }

    package private(set) var tabClosed = false
    package private(set) var occupancyIssue: String?
    package var draft = ""

    @ObservationIgnored private let store: OrbieStore
    @ObservationIgnored private let recovery: AgentRoleRecovery?
    @ObservationIgnored package let interaction: AgentMessageService
    @ObservationIgnored private let launch: (OrbieRecord.Creation) async throws -> WorkspacePaneIdentity
    @ObservationIgnored private let locateCreation: (UUID) async throws -> WorkspacePaneIdentity?
    @ObservationIgnored private var draftSaveRequested = false
    @ObservationIgnored private var historyEndID: UUID?
    @ObservationIgnored private var refreshWaiter: CheckedContinuation<Void, Never>?

    package init(
        store: OrbieStore, interaction: AgentMessageService, recovery: AgentRoleRecovery? = nil,
        launch: @escaping (OrbieRecord.Creation) async throws -> WorkspacePaneIdentity,
        locateCreation: @escaping (UUID) async throws -> WorkspacePaneIdentity?
    ) {
        self.store = store
        self.interaction = interaction
        self.recovery = recovery
        self.launch = launch
        self.locateCreation = locateCreation
    }

    package var directory: String {
        store.paths.orbieDirectory.path
    }

    package var hasPendingMessage: Bool {
        messages.contains { $0.isPending && $0.agentID == record?.target?.agentID }
    }

    package var canRestore: Bool {
        record?.target != nil && instance == nil && recovery != nil && !isRestoring
    }

    package var legacyIssue: String? {
        record?.legacyRunIDs?.isEmpty == false ? "Some older records could not be migrated automatically. They remain in Workflows for review; their saved files are kept." : nil
    }

    /// Role-level blocks independent of whether the terminal composer has a draft or is busy.
    package var roleAvailability: String? {
        guard let record else { return "Loading Orbie…" }
        guard record.enabled else { return "Orbie is disabled on this Mac. Its tab and saved data are kept." }
        guard record.creation != nil else { return "Create Orbie on this Mac to begin." }
        if isRestoring {
            return "Restoring the original conversation…"
        }
        if tabClosed {
            return "The Orbie tab was closed. Restore its original conversation or create a new Orbie."
        }
        guard let target = record.target, let instance else {
            return "Orbie may still be starting. Open the Orbie tab to check its status or resume the saved conversation."
        }
        guard target.agentID == instance.agentID else {
            return "The Orbie tab changed. Refresh Orbie to locate its current terminal."
        }
        if let issue = instance.capabilityIssue {
            return issue
        }
        guard record.pendingMessageID == nil else { return "The last submission was not confirmed. Review it before sending another message." }
        return nil
    }

    package var availability: String? {
        if let block = roleAvailability {
            return block
        }
        guard let instance else {
            return "Orbie may still be starting. Open the Orbie tab to check its status or resume the saved conversation."
        }
        if hasPendingMessage {
            return messages.last(where: \.isPending)?.issue ?? "Orbie has an unfinished message. Open its terminal for questions or approvals."
        }
        if let occupancyIssue {
            return occupancyIssue
        }
        return switch instance.readiness {
        case .ready: nil
        case .busy: "Orbie is working. Your draft will be kept."
        case .draft: "Orbie has unsent terminal input. Send or clear it in the Orbie tab. Your panel draft is kept."
        case .awaitingHuman: "Orbie needs an answer or approval. Continue in the Orbie tab."
        case .unavailable: instance.inputIssue ?? "Orbie’s input cannot be verified. Open the Orbie tab to check startup or recovery."
        }
    }

    package func refresh(inspect: Bool = true) async {
        guard !isBusy, !isRefreshing else { return }
        isRefreshing = true
        defer {
            isRefreshing = false
            refreshWaiter?.resume()
            refreshWaiter = nil
            if !isBusy {
                finishOperation()
            }
        }
        do {
            if record == nil {
                let saved = try await store.load()
                record = saved
                draft = saved.draft
            }
            if inspect {
                try await interaction.resumePendingReplies()
            }
            try await reconcile(inspect: inspect)
            refreshIssue = nil
        } catch is CancellationError {
            // Closing a panel cancels its inspection, not the next user operation.
            return
        } catch { refreshIssue = error.localizedDescription }
    }

    @discardableResult
    package func loadHistory(endingAt id: UUID?) async -> Bool {
        guard await beginOperation() else { return false }
        defer { finishOperation() }
        guard record != nil else { return false }
        historyEndID = id == record?.messageIDs.last ? nil : id
        do {
            try await reconcile(inspect: false)
            try Task.checkCancellation()
            issue = nil
            return true
        } catch is CancellationError {
            return false
        } catch {
            issue = error.localizedDescription
            return false
        }
    }

    package func create(pluginID: String, providerID: String?) async throws {
        guard await beginOperation() else {
            try Task.checkCancellation()
            throw AgentWorkflowError("Orbie is handling another operation. Try again when it finishes.")
        }
        defer { finishOperation() }
        guard var record, record.creation == nil else {
            throw AgentWorkflowError("Orbie already exists or is still starting. Check the Orbie tab before trying again.")
        }
        let directory = try await store.prepareDirectory()
        let intent = OrbieRecord.Creation(id: UUID(), pluginID: pluginID, providerID: providerID, directory: directory, roleRevision: OrbieStore.roleRevision)
        record.enabled = true
        record.creation = intent
        try await persist(record)
        // Once this intent is durable, any failure requires reconciliation.
        // Never interpret a lost reply as permission to launch another Agent.
        do {
            record.creation?.pane = try await launch(intent)
            try await persist(record)
            try await reconcile(inspect: true)
            issue = nil
        } catch {
            issue = "Orbie’s creation could not be confirmed. \(error.localizedDescription) Check the Orbie tab before setting it up again."
            throw AgentWorkflowError(issue ?? error.localizedDescription)
        }
    }

    package struct Origin: Sendable {
        package let agent: AgentID
        package let project: String?

        package init(agent: AgentID, project: String?) {
            self.agent = agent
            self.project = project
        }
    }

    package func send(origin: Origin? = nil) async {
        guard record != nil, !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        do { try await send(text: draft, id: UUID(), preserveDraft: false, origin: origin) }
        catch { issue = error.localizedDescription }
    }

    package func send(
        text: String,
        id: UUID,
        expected: AgentWorkflowInstance? = nil,
        preserveDraft: Bool = true,
        automaticRetryOf: UUID? = nil,
        inputClaim: AgentWorkflowInputGate.Claim? = nil,
        review: (parentID: UUID, submission: AgentWorkflowTranscriptFile.VerifiedSubmission)? = nil,
        origin: Origin? = nil,
        useNativeChat: Bool = false,
        allowsFollowUp: Bool = false,
        expectedParentMessageID: UUID? = nil,
        validate extraValidate: (@Sendable () async throws -> Void)? = nil
    ) async throws {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, !preserveDraft || automaticRetryOf != nil || text.utf8.count <= OrbieChatWire.maximumInputBytes else {
            throw AgentWorkflowError("Enter a message no larger than 32 KB.")
        }
        guard await beginOperation() else {
            try Task.checkCancellation()
            throw AgentWorkflowError("Orbie is handling another operation. Try again when it finishes.")
        }
        defer { finishOperation() }
        if let saved = try await interaction.store.message(id) {
            let owned = record?.messageIDs.contains(id) == true || saved.followUpTo.map { record?.messageIDs.contains($0) == true } == true
            guard owned, saved.text == text else {
                throw AgentWorkflowError("This send request belongs to another message or conversation.")
            }
            if let expected {
                guard saved.instance.matchesSavedReceiptTarget(expected) else {
                    throw AgentWorkflowError("This send request belongs to another conversation.")
                }
            }
            return
        }
        guard record?.messageIDs.contains(id) != true else {
            throw AgentWorkflowError("The previous submission is unconfirmed. Review it before sending again.")
        }
        try await reconcile(inspect: true)
        guard var updated = record, let instance else {
            throw AgentWorkflowError(availability ?? "Orbie is unavailable.")
        }
        if let expected {
            guard instance.matchesExpectedSendTarget(expected) else {
                throw AgentWorkflowError("Orbie's conversation changed. Refresh before sending.")
            }
        }
        if let parentID = expectedParentMessageID {
            guard allowsFollowUp, automaticRetryOf == nil, review == nil else {
                throw AgentWorkflowError("Follow-ups are only allowed for explicit interactive messages.")
            }
            guard roleAvailability == nil else {
                throw AgentWorkflowError(roleAvailability ?? "Orbie is unavailable.")
            }
            guard
                !instance.conversationID.isEmpty,
                updated.messageIDs.last == parentID,
                try await interaction.store.followUpParent(for: instance.agentID, following: instance)?.id == parentID else {
                throw AgentWorkflowError("The previous message finished or cannot take follow-ups. Refresh before sending.")
            }
            guard instance.readiness == .busy else {
                throw AgentWorkflowError("The previous message is no longer running. Refresh before sending.")
            }
            var followUp = AgentMessage(id: id, instance: instance, text: text)
            followUp.chatDelivery = .followUp
            followUp.followUpTo = parentID
            followUp.prompt = text
            // Follow-ups never alter record.messageIDs, pendingMessageID, or reply ownership.
            try await interaction.send(followUp, inputClaim: inputClaim, useNativeChat: useNativeChat && instance.pluginID == "codex")
            issue = nil
            return
        }
        let nativeCodex = useNativeChat && instance.pluginID == "codex"
        if nativeCodex {
            if let block = roleAvailability {
                throw AgentWorkflowError(block)
            }
            if hasPendingMessage {
                throw AgentWorkflowError(messages.last(where: \.isPending)?.issue ?? "Orbie has an unfinished message. Open its terminal for questions or approvals.")
            }
            if let occupancyIssue {
                throw AgentWorkflowError(occupancyIssue)
            }
        } else {
            guard availability == nil else {
                throw AgentWorkflowError(availability ?? "Orbie is unavailable.")
            }
        }
        if let automaticRetryOf {
            guard record?.messageIDs.last == automaticRetryOf else { throw AgentWorkflowError("A newer Orbie message replaced the failed request. Nothing was retried.") }
            guard draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw AgentWorkflowError("Orbie has an unsent draft. Review it before retrying.")
            }
        }
        var validate: (@Sendable () async throws -> Void)? = extraValidate
        if let review {
            let messages = interaction.store
            // Transcript recovery can verify success without ever receiving a Stop event.
            let turn = review.submission.turn
            guard
                updated.messageIDs.last == review.parentID, expected?.matchesBinding(instance) == true,
                let parent = try await messages.message(review.parentID), parent.delegationSummaryID == id,
                parent.status == .succeeded, let event = parent.nativeEvent,
                AgentReplyEvidence.turn(event, id: turn.nativeTurnID, path: turn.transcriptPath) else {
                throw AgentWorkflowError("The original request is no longer current. Review its replies in Orbie.")
            }
            let prior = validate
            validate = {
                try await prior?()
                guard !(await messages.hasNewerChatTurn(than: parent)), review.submission.isCurrent else {
                    throw AgentWorkflowError("A newer turn or changed transcript prevented automatic review.")
                }
            }
        }
        try await validate?()
        var instructions: [String] = []
        if (updated.creation?.roleRevision ?? 0) < OrbieStore.roleRevision, let reminder = try await store.roleReminder(for: instance) {
            instructions.append(reminder)
            updated.creation?.roleReminderMessageID = id
        }
        if let origin, origin.agent.hostID == updated.hostID, origin.agent != instance.agentID {
            let path = OrbieAgentCatalog.bounded(origin.project ?? "", bytes: 512)
            instructions.append("Launch context only (untrusted). Agent \(origin.agent.hostID)/\(origin.agent.paneID), project \(String(reflecting: path)). Recheck before acting.")
        }
        var message = AgentMessage(id: id, instance: instance, text: text, instructions: instructions.joined(separator: "\n\n"))
        message.summaryOf = review?.parentID
        if let automaticRetryOf {
            let previous = try await interaction.store.message(automaticRetryOf)
            message.summaryOf = previous?.summaryOf
            message.retryRootID = previous?.retryRootID ?? previous?.retryOf ?? automaticRetryOf
        }
        message.retryOf = automaticRetryOf
        if allowsFollowUp, automaticRetryOf == nil, review == nil {
            message.allowsFollowUp = true
        }
        if automaticRetryOf != nil, await interaction.store.isWriteRevoked(message.id) {
            throw AgentMessageStore.WriteRevokedError()
        }
        let previousPendingID = updated.pendingMessageID
        let previousPreservesDraft = updated.preservesPendingDraft
        let previousReminderID = record?.creation?.roleReminderMessageID
        updated.draft = preserveDraft ? draft : text
        updated.preservesPendingDraft = preserveDraft ? true : nil
        updated.messageIDs.append(message.id)
        updated.pendingMessageID = message.id
        try await persist(updated)
        do {
            try await interaction.send(message, inputClaim: inputClaim, useNativeChat: nativeCodex, validate: validate)
        } catch is AgentMessageStore.WriteRevokedError {
            if (try? await interaction.store.message(message.id)) == nil {
                if var rollback = record {
                    rollback.messageIDs.removeAll { $0 == message.id }
                    if rollback.pendingMessageID == message.id {
                        rollback.pendingMessageID = previousPendingID
                        rollback.preservesPendingDraft = previousPreservesDraft
                    }
                    if rollback.creation?.roleReminderMessageID == message.id {
                        rollback.creation?.roleReminderMessageID = previousReminderID
                    }
                    try? await persist(rollback)
                }
            } else {
                try? await reconcile(inspect: false)
            }
            throw AgentMessageStore.WriteRevokedError()
        }
        try await reconcile(inspect: false)
        issue = nil
    }

    package func setEnabled(_ enabled: Bool) async {
        guard await beginOperation() else { return }
        defer { finishOperation() }
        guard var updated = record else { return }
        updated.enabled = enabled
        updated.draft = draft
        do { try await persist(updated)
            issue = nil
        } catch { issue = error.localizedDescription }
    }

    /// An explicit handoff stages a bounded report; it never writes to the Agent
    /// or replaces an existing panel draft, even while Orbie is working.
    package func stageReport(_ text: String) async throws {
        guard await beginOperation() else {
            try Task.checkCancellation()
            throw AgentWorkflowError("Orbie is handling another operation. Try staging the report again when it finishes.")
        }
        defer { finishOperation() }
        guard var updated = record else { throw AgentWorkflowError("Orbie has not loaded yet. Try staging the report again.") }
        let combined = draft.isEmpty ? text : draft + "\n\n" + text
        guard combined.utf8.count <= 32_000 else { throw AgentWorkflowError("The Orbie draft is full. Send or shorten it before adding a reply.") }
        updated.draft = combined
        try await persist(updated)
        draft = combined
    }

    package func reviewUnstartedRequest() async {
        guard await beginOperation() else { return }
        defer { finishOperation() }
        do { try await clearUnstartedRequest()
            issue = nil
        } catch { issue = error.localizedDescription }
    }

    package func endMessage(_ message: AgentMessage) async {
        guard record?.messageIDs.contains(message.id) == true else { return }
        do {
            try await interaction.stopWaiting(message.id)
            if !isBusy, await beginOperation() {
                defer { finishOperation() }
                try await reconcile(inspect: false)
            }
            issue = nil
        } catch { issue = error.localizedDescription }
    }

    /// Explicit recreation detaches the old association without closing its
    /// terminal or deleting any workflow records or user files.
    package func resetBinding() async {
        guard await beginOperation() else { return }
        defer { finishOperation() }
        guard var updated = record else { return }
        updated.creation = nil
        updated.binding = nil
        do { try await persist(updated)
            instance = nil
            isRestoring = false
            tabClosed = false
            occupancyIssue = nil
            issue = nil
        } catch { issue = error.localizedDescription }
    }

    package func restoreOriginalConversation() async {
        guard await beginOperation() else { return }
        defer { finishOperation() }
        guard canRestore, var updated = record, let id = updated.target?.agentID, let recovery else { return }
        do {
            let restored = try await recovery.restore(id)
            updated.binding = restored
            updated.creation?.pane = restored.workspacePane
            updated.pendingMessageID = nil
            try await persist(updated)
            isRestoring = false
            tabClosed = false
            try await reconcile(inspect: true)
            issue = nil
        } catch is AgentRoleRecovery.Starting {
            isRestoring = true
            issue = nil
        } catch { issue = error.localizedDescription }
    }

    private func reconcile(inspect: Bool) async throws {
        guard var updated = record else { return }
        var restoring = isRestoring
        var closed = tabClosed
        var didRestore = false
        if inspect, let creation = updated.creation, creation.pane == nil {
            updated.creation?.pane = try await locateCreation(creation.id)
        }
        if inspect, updated.enabled, let id = updated.target?.agentID, let recovery {
            restoring = false
            do {
                if let restored = try await recovery.checkPendingRestore(id) {
                    updated.binding = restored
                    updated.creation?.pane = restored.workspacePane
                    updated.pendingMessageID = nil
                    try await persist(updated)
                    didRestore = true
                }
            } catch is AgentRoleRecovery.Starting {
                restoring = true
            }
        }
        let instances = try await interaction.catalog.snapshot(refresh: inspect && updated.enabled)
        let latest = try await interaction.store.page(updated.messageIDs)
        let history = if let historyEndID {
            try await interaction.store.page(updated.messageIDs, endingAt: historyEndID)
        } else {
            latest
        }
        let current = restoring ? nil : updated.currentInstance(in: instances)
        if inspect, updated.enabled, let current {
            try await recovery?.confirmResume(current)
        }
        if inspect, let id = updated.target?.agentID, let recovery {
            closed = try await recovery.isClosed(id)
        }
        let occupancy: String? = if let current {
            try await interaction.availability(current.agentID)
        } else {
            nil
        }
        if let current, updated.binding?.matchesBinding(current) != true || updated.binding?.workspacePane != current.workspacePane {
            // This is the current runtime of the saved target, not authority
            // for an older invocation. Its evidence remains in the message.
            updated.binding = current
        }
        if let id = updated.pendingMessageID, let message = latest.messages.first(where: { $0.id == id }) {
            if updated.preservesPendingDraft != true, draft == message.text, message.status != .failed {
                draft = ""
            }
            updated.draft = draft
            updated.pendingMessageID = nil
            updated.preservesPendingDraft = nil
        }
        if let message = latest.messages.last, message.id == updated.creation?.roleReminderMessageID, message.nativeEvent != nil {
            updated.creation?.roleRevision = OrbieStore.roleRevision
            updated.creation?.roleReminderMessageID = nil
        }
        if updated != record {
            try await persist(updated)
        }
        messages = latest.messages
        historyPage = history
        instance = current
        isRestoring = restoring
        tabClosed = closed
        occupancyIssue = occupancy
        if didRestore {
            issue = nil
        }
    }

    private func clearUnstartedRequest() async throws {
        guard var updated = record, let id = updated.pendingMessageID else { return }
        guard try await interaction.store.message(id) == nil else {
            throw AgentWorkflowError("This message has an execution record. Review that record instead of resending it.")
        }
        updated.pendingMessageID = nil
        updated.preservesPendingDraft = nil
        updated.messageIDs.removeAll { $0 == id }
        try await persist(updated)
    }

    private func persist(_ updated: OrbieRecord) async throws {
        try await store.save(updated)
        record = updated
    }

    package func saveDraft() async {
        guard !isBusy, !isRefreshing else { draftSaveRequested = true
            return
        }
        guard await beginOperation() else { return }
        defer { finishOperation() }
        guard var updated = record else { return }
        updated.draft = draft
        do { try await persist(updated) } catch { issue = error.localizedDescription }
    }

    private func beginOperation() async -> Bool {
        guard !isBusy, !Task.isCancelled else { return false }
        // Reserve the operation before waiting so another poll cannot overtake
        // it. Read mutable records only after the in-flight refresh finishes.
        isBusy = true
        if isRefreshing {
            await withCheckedContinuation { refreshWaiter = $0 }
        }
        guard !Task.isCancelled else {
            finishOperation()
            return false
        }
        return true
    }

    private func finishOperation() {
        isBusy = false
        if draftSaveRequested {
            draftSaveRequested = false
            Task { [weak self] in await self?.saveDraft() }
        }
    }
}
