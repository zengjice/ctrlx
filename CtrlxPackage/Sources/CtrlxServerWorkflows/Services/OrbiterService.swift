import CtrlxServerCore
import CtrlxCore
import CtrlxNetworking
import Foundation
import Observation

@MainActor
@Observable
final package class OrbiterService {
    package private(set) var index: OrbiterIndex?
    package private(set) var instances: [AgentWorkflowInstance] = []
    package private(set) var messages: [AgentMessage] = []
    package private(set) var historyPage = AgentMessagePage()
    @ObservationIgnored private var historyEndID: UUID?
    package private(set) var isBusy = false
    @ObservationIgnored private var isUpdating = false
    @ObservationIgnored private var updateWaiter: CheckedContinuation<Void, Never>?
    @ObservationIgnored private var draftSaveRequested = false
    package private(set) var closedAgents = Set<AgentID>()
    package private(set) var restoringAgents = Set<AgentID>()
    package private(set) var recoveryIssues: [AgentID: String] = [:]
    package var issue: String?
    package private(set) var occupancy: [AgentID: String] = [:]
    package struct LocalDraftAccess {
        package let text: @MainActor (String) -> String
        package let hasAttachments: @MainActor (String) -> Bool
        package let hasUnconfirmedAttempt: @MainActor (String) -> Bool
        package let initializeInitial: @MainActor (String, UUID, String) -> Void
        package let migrateKey: @MainActor (String, String) -> Void
        package let consumeInitial: @MainActor (String, String) -> Void

        package init(
            text: @escaping @MainActor (String) -> String,
            hasAttachments: @escaping @MainActor (String) -> Bool,
            hasUnconfirmedAttempt: @escaping @MainActor (String) -> Bool,
            initializeInitial: @escaping @MainActor (String, UUID, String) -> Void,
            migrateKey: @escaping @MainActor (String, String) -> Void,
            consumeInitial: @escaping @MainActor (String, String) -> Void
        ) {
            self.text = text
            self.hasAttachments = hasAttachments
            self.hasUnconfirmedAttempt = hasUnconfirmedAttempt
            self.initializeInitial = initializeInitial
            self.migrateKey = migrateKey
            self.consumeInitial = consumeInitial
        }
    }

    package var draft = OrbiterDraft()
    package var drafts: [String: String] = [:]
    @ObservationIgnored package var localDraftAccess: LocalDraftAccess?

    package func effectiveLocalDraft(for id: String) -> String {
        localDraftAccess?.text(id) ?? drafts[id] ?? ""
    }

    package func hasLocalAttachments(for id: String) -> Bool {
        localDraftAccess?.hasAttachments(id) ?? false
    }

    package func hasUnconfirmedLocalAttempt(for id: String) -> Bool {
        localDraftAccess?.hasUnconfirmedAttempt(id) ?? false
    }

    @ObservationIgnored package let vocabulary: PersonalVocabularyClient
    @ObservationIgnored package let store: OrbiterStore
    @ObservationIgnored private let recovery: AgentRoleRecovery?
    @ObservationIgnored package let interaction: AgentMessageService
    @ObservationIgnored package let enabled: () -> Bool
    @ObservationIgnored private let forkSource: () async throws -> AgentWorkflowInstance
    @ObservationIgnored private let placeAssociated: (AgentWorkflowInstance) async throws -> AgentWorkflowInstance
    @ObservationIgnored private let launch: (OrbiterCreation) async throws -> WorkspacePaneIdentity
    @ObservationIgnored private let locateCreation: (UUID) async throws -> WorkspacePaneIdentity?

    package init(
        store: OrbiterStore,
        interaction: AgentMessageService,
        recovery: AgentRoleRecovery? = nil,
        vocabulary: PersonalVocabularyClient = .liveValue,
        enabled: @escaping () -> Bool,
        forkSource: @escaping () async throws -> AgentWorkflowInstance,
        placeAssociated: @escaping (AgentWorkflowInstance) async throws -> AgentWorkflowInstance = { $0 },
        launch: @escaping (OrbiterCreation) async throws -> WorkspacePaneIdentity,
        locateCreation: @escaping (UUID) async throws -> WorkspacePaneIdentity?
    ) {
        self.vocabulary = vocabulary
        self.store = store
        self.interaction = interaction
        self.enabled = enabled
        self.recovery = recovery
        self.forkSource = forkSource
        self.placeAssociated = placeAssociated
        self.launch = launch
        self.locateCreation = locateCreation
    }

    package var agents: [OrbiterRecord] {
        index?.agents ?? []
    }

    package var contacts: [OrbiterRecord] {
        agents.filter { $0.bot.map { [.active, .disabled].contains($0.effectiveState) } == true }
    }

    package var vocabularyBot: OrbiterRecord? {
        contacts.first { $0.bot?.kind == .vocabulary && $0.bot?.effectiveState == .active }
    }

    package func loadAssociations() async {
        do { try await loadIndex() }
        catch { issue = error.localizedDescription }
    }

    package func loadIndex() async throws {
        guard index == nil else { return }
        var saved = try await store.load()
        // Only a cold load can distinguish an interrupted launch from one still preparing a receipt.
        for i in saved.agents.indices where saved.agents[i].scheduleNoticePending == true {
            guard let id = saved.agents[i].scheduledMessageID else { continue }
            let ownedInStore = if saved.agents[i].messageIDs.contains(id) {
                try await interaction.store.message(id) != nil
            } else {
                false
            }
            guard !ownedInStore else { continue }
            saved.agents[i].messageIDs.removeAll { $0 == id }
            saved.agents[i].scheduledMessageID = nil
            saved.agents[i].scheduleIssue = "The Host stopped before scheduled delivery could be confirmed. Check the Bot before retrying."
        }
        guard index == nil else { return }
        index = saved
        draft = saved.draft
        drafts = Dictionary(uniqueKeysWithValues: saved.agents.map { ($0.id, $0.draft) })
    }

    package func record(forChatID id: String) -> OrbiterRecord? {
        agents.first { $0.id == id } ?? agents.first { $0.previousChatIDs?.contains(id) == true }
    }

    package func currentInstance(_ record: OrbiterRecord) -> AgentWorkflowInstance? {
        if let id = record.agentID, restoringAgents.contains(id) || recoveryIssues[id] != nil {
            return nil
        }
        guard let current = record.agentID?.resolve(in: instances, identity: { $0.agentID }).value else { return nil }
        if let bot = record.bot {
            guard current.pluginID == bot.engine, current.workingDirectory == bot.directory else { return nil }
            if let bound = record.binding {
                guard
                    current.matchesBinding(bound) || current.matchesConversation(bound)
                    || (bound.conversationID.isEmpty && current.matchesProcess(bound)) else { return nil }
            }
        }
        return current
    }

    package func history(_ record: OrbiterRecord) -> [AgentMessage] {
        if historyChatID == record.id {
            return historyPage.messages
        }
        return record.messageIDs.compactMap { id in messages.first { $0.id == id } }
    }

    package func readHistory(_ record: OrbiterRecord, endingAt id: UUID?) async throws -> AgentMessagePage {
        try await interaction.store.page(record.messageIDs, endingAt: id)
    }

    @discardableResult
    package func loadHistory(endingAt id: UUID?, forAgentID expectedID: String? = nil) async -> Bool {
        guard
            let selection = historyChatID, expectedID == nil || expectedID == selection,
            (try? await begin()) != nil else { return false }
        defer { finishOperation() }
        guard historyChatID == selection, let record = agents.first(where: { $0.id == selection }) else { return false }
        historyEndID = id == record.messageIDs.last ? nil : id
        let loaded = await refreshContents(inspect: false)
        return loaded && historyChatID == selection && !Task.isCancelled
    }

    /// Role-level blocks independent of whether the terminal composer has a draft or is busy.
    package func roleAvailability(_ record: OrbiterRecord) -> String? {
        guard enabled() else { return "Enable Orbie on this Mac before sending messages." }
        if let bot = record.bot, bot.effectiveState != .active {
            return "This Orbiter is \(bot.effectiveState.rawValue). Restore or enable it in Manage Orbiters before sending."
        }
        if let id = record.agentID, let issue = recoveryIssues[id] {
            return issue
        }
        if let id = record.agentID, restoringAgents.contains(id) {
            return "Restoring the original conversation…"
        }
        if canStartBot(record) {
            return nil
        }
        guard let current = currentInstance(record) else { return "This Orbiter is unavailable. Open its tab to check startup or recovery." }
        if let issue = current.capabilityIssue {
            return issue
        }
        return nil
    }

    package func availability(_ record: OrbiterRecord) -> String? {
        if let block = roleAvailability(record) {
            return block
        }
        if canStartBot(record) {
            return nil
        }
        guard let current = currentInstance(record) else { return "This Orbiter is unavailable. Open its tab to check startup or recovery." }
        if let issue = occupancy[current.agentID] {
            return issue
        }
        switch current.readiness {
        case .ready: return nil
        case .busy: return "This Orbiter is working. Your draft is kept."
        case .draft: return "This Orbiter has unsent terminal input. Your draft is kept."
        case .awaitingHuman: return "Answer the question or review the approval in the Orbiter tab."
        case .unavailable: return current.inputIssue ?? "The Orbiter’s input cannot be verified. Check its tab."
        }
    }

    package func recordForNavigation(_ id: String) async throws -> OrbiterRecord {
        guard let record = try await store.load().agents.first(where: { $0.id == id }) else { throw AgentWorkflowError("This conversation is no longer listed in Orbiters.") }
        return record
    }

    package func refresh(inspect: Bool = true) async {
        guard !isBusy, !isUpdating else { return }
        isUpdating = true
        defer { finishUpdate() }
        await refreshContents(inspect: inspect)
    }

    @discardableResult
    private func refreshContents(inspect: Bool) async -> Bool {
        do {
            if inspect {
                try await interaction.resumePendingReplies()
            }
            try await reconcile(inspect: inspect)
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

    package func saveDrafts() async {
        guard !isBusy, !isUpdating else {
            draftSaveRequested = true
            return
        }
        guard let index else { return }
        isUpdating = true
        defer { finishUpdate() }
        do { try await persist(index) } catch { issue = error.localizedDescription }
    }

    package func shutdown() async {
        await saveDrafts()
    }

    @discardableResult
    package func create(
        pluginID: String,
        providerID: String?,
        modelSelection: AgentModelSelection? = nil,
        requestedModelSelection: AgentModelSelection? = nil,
        resolveModelSelection: (@MainActor () async throws -> AgentModelSelection?)? = nil,
        fork: Bool = false,
        requestedSource: AgentWorkflowInstance? = nil,
        configuration: OrbiterDraft? = nil,
        reuseCreation: Bool = false,
        vocabularyTask: VocabularyOrbiterTask? = nil,
        delegatedMessageID: UUID? = nil,
        homeDirectory: String = FileManager.default.homeDirectoryForCurrentUser.path
    ) async throws -> String {
        try await begin()
        defer { finishOperation() }
        var draft = configuration ?? self.draft
        if let task = vocabularyTask {
            guard !fork, requestedSource == nil, task.version == 1 else { throw AgentWorkflowError("Vocabulary collection requires a new preset conversation.") }
            _ = try task.input.expectedCollection()
            draft = OrbiterDraft(id: draft.id, title: VocabularyOrbiterTask.title, goal: VocabularyOrbiterTask.prompt, directory: await store.materialsDirectory(draft.id))
        }
        try await reconcile(inspect: true)
        try draft.validate()
        guard enabled(), index != nil else { throw AgentWorkflowError("Enable Orbie before creating an Orbiter.") }
        let text = [draft.goal, draft.source, draft.materials].filter { !$0.isEmpty }.joined(separator: "\n\n")
        let effectiveRequestedModel = requestedModelSelection ?? modelSelection
        if let existing = agents.first(where: { $0.creation?.id == draft.id }) {
            let existingRequestedModel = existing.creation?.requestedModelSelection ?? existing.creation?.modelSelection
            guard
                reuseCreation, let creation = existing.creation, creation.forkSource == nil,
                creation.pluginID == pluginID, creation.providerID == providerID,
                existingRequestedModel == effectiveRequestedModel,
                creation.title == draft.title, creation.directory == draft.directory,
                creation.initialInput == text, creation.vocabularyTask == vocabularyTask, creation.delegatedMessageID == delegatedMessageID, !fork else {
                throw AgentWorkflowError("This creation ID is already recorded. Check the existing Orbiter before retrying.")
            }
            return existing.id
        }
        if vocabularyTask == nil {
            try OrbieDirectoryGuard.validateNonOrbieLaunchDirectory(
                draft.directory,
                orbieDirectory: store.paths.orbieDirectory.path,
                homeDirectory: homeDirectory
            )
        }
        if vocabularyTask != nil {
            guard let assistant = vocabularyBot else { throw AgentWorkflowError("Enable the Vocabulary Assistant in Manage Orbiters first.") }
            try await checkBotIdle(assistant)
            guard effectiveLocalDraft(for: assistant.id).isEmpty, !hasLocalAttachments(for: assistant.id), !hasUnconfirmedLocalAttempt(for: assistant.id), availability(assistant) == nil else {
                throw AgentWorkflowError("Check the Vocabulary Assistant’s pending input first.")
            }
        }
        let source: AgentWorkflowInstance?
        if fork, let requestedSource {
            guard
                let record = agents.first(where: { $0.agentID == requestedSource.agentID }),
                let current = currentInstance(record), current.matchesBinding(requestedSource),
                availability(record) == nil else {
                throw AgentWorkflowError("The source conversation changed or is busy. Review it before forking.")
            }
            source = current
        } else {
            source = fork ? try await forkSource() : nil
        }
        guard source == nil || (source?.pluginID == pluginID && source?.readiness == .ready && UUID(uuidString: source?.conversationID ?? "") != nil) else {
            throw AgentWorkflowError("Fork requires a ready, verified conversation with the same engine. Choose New Conversation to use another engine.")
        }
        let resolvedModelSelection: AgentModelSelection? = if let resolveModelSelection {
            try await resolveModelSelection()
        } else {
            modelSelection
        }
        let creation = OrbiterCreation(
            id: draft.id,
            title: draft.title,
            directory: draft.directory,
            pluginID: pluginID,
            providerID: providerID,
            modelSelection: resolvedModelSelection,
            requestedModelSelection: effectiveRequestedModel,
            forkSource: source,
            initialInput: text,
            vocabularyTask: vocabularyTask,
            delegatedMessageID: delegatedMessageID
        )
        return try await launchOrbiter(creation, resetDraft: configuration == nil)
    }

    package func forkForOrbie(_ destination: OrbiterDraft, caller: AgentID, sourceID: String, conversationID: String, runtimeID: String) async throws -> String {
        try await begin()
        defer { finishOperation() }
        try destination.validateDestination()
        try await reconcile(inspect: true)
        guard enabled(), index?.hostID == caller.hostID else { throw AgentWorkflowError("Enable Orbie on this Host first.") }
        func matches(_ candidate: AgentWorkflowInstance) -> Bool {
            sourceID == "\(candidate.hostID.uuidString)/\(candidate.agentID.paneID.uuidString)"
                && candidate.conversationID == conversationID && candidate.processRuntimeID == runtimeID
                && candidate.workingDirectory == destination.directory
        }
        // Resolve a lost reply even if the original Agent has since closed.
        if let existing = agents.first(where: { $0.creation?.id == destination.id }) {
            guard
                let creation = existing.creation, creation.orbieForkCaller == caller,
                creation.title == destination.title, let source = creation.forkSource, matches(source) else {
                throw AgentWorkflowError("A Fork retry must keep the original source and destination.")
            }
            guard existing.forkNotStarted == true, existing.pane == nil else { return existing.id }
            _ = try await verifiedOrbieForkSource(source, caller: caller)
            var retry = existing
            retry.forkNotStarted = nil
            // Persist the in-flight intent before crossing the launch boundary again.
            try await replace(retry)
            return try await finishLaunch(retry, resetDraft: false)
        }
        guard let expected = instances.first(where: { matches($0) }) else {
            throw AgentWorkflowError("Refresh agents discover and verify the source conversation and project directory.")
        }
        let source = try await verifiedOrbieForkSource(expected, caller: caller)
        let creation = OrbiterCreation(id: destination.id, title: destination.title, directory: destination.directory, pluginID: source.pluginID, providerID: nil, forkSource: source, orbieForkCaller: caller)
        return try await launchOrbiter(creation, resetDraft: false)
    }

    package func verifiedOrbieForkSource(_ expected: AgentWorkflowInstance, caller: AgentID) async throws -> AgentWorkflowInstance {
        guard
            expected.hostID == caller.hostID, expected.agentID != caller,
            AgentForkSource.isValidSessionID(expected.conversationID, pluginID: expected.pluginID) else {
            throw AgentWorkflowError("Choose another verified Agent on this Host for Fork.")
        }
        let current = try await interaction.inspectBinding(expected)
        guard
            enabled(), current.workspacePane == expected.workspacePane, current.paneID == expected.paneID,
            current.workingDirectory == expected.workingDirectory, current.capabilityIssue == nil,
            current.readiness == .ready || current.readiness == .busy else {
            throw AgentWorkflowError("The Fork source changed or cannot be copied. Check its project, conversation and input state.")
        }
        return current
    }

    private func launchOrbiter(_ creation: OrbiterCreation, resetDraft: Bool) async throws -> String {
        guard enabled(), var updated = index else { throw AgentWorkflowError("Enable Orbie before creating an Orbiter.") }
        let text = creation.initialInput ?? ""
        var record = OrbiterRecord(creation: creation, sourceAgentID: creation.forkSource?.agentID, draft: localDraftAccess == nil ? text : "")
        if creation.vocabularyTask != nil {
            record.vocabularyBotID = vocabularyBot?.bot?.id
        }
        if !text.isEmpty {
            record.materialsDirectories = try [await store.prepareMaterials(creation, text: text)]
        }
        updated.agents.append(record)
        if let localDraftAccess {
            localDraftAccess.initializeInitial(record.id, creation.id, text)
        } else {
            drafts[record.id] = text
        }
        try await persist(updated)
        return try await finishLaunch(record, resetDraft: resetDraft)
    }

    package func finishLaunch(_ intent: OrbiterRecord, resetDraft: Bool) async throws -> String {
        guard let creation = intent.creation, let hostID = index?.hostID else { throw AgentWorkflowError("Missing Orbiter creation intent.") }
        var record = intent
        do {
            let oldKey = record.id
            record.pane = try await launch(creation)
            record.agentID = record.pane.map { AgentID(hostID: hostID, paneID: $0.paneID) }
            record.retainChatID(oldKey)
            if record.id != oldKey {
                drafts[record.id] = drafts.removeValue(forKey: oldKey)
                localDraftAccess?.migrateKey(oldKey, record.id)
            }
            try await replace(record, previousID: oldKey)
            if resetDraft {
                draft = OrbiterDraft()
            }
            if let index {
                try await persist(index)
            }
            // The creation action opens the Agent with the captured material in
            // its draft. It never schedules hidden work or retries a lost write.
            try await reconcile(inspect: true)
            issue = nil
            return record.id
        } catch let error as OrbieSessionPlacement.NotStarted where record.bot != nil && record.pane == nil {
            record.creation = nil
            try await replace(record)
            throw error
        } catch let error as OrbieSessionPlacement.NotStarted where creation.orbieForkCaller != nil && record.pane == nil {
            record.forkNotStarted = true
            try await replace(record)
            issue = "Fork did not start: \(error.localizedDescription) Retry with the same request."
            throw error
        } catch {
            issue = "Creation was not fully confirmed: \(error.localizedDescription) The draft and any created tab are kept."
            throw error
        }
    }

    package func associate(_ candidate: AgentWorkflowInstance) async throws -> String {
        try await begin()
        defer { finishOperation() }
        try await reconcile(inspect: true)
        guard
            enabled(), var updated = index, candidate.hostID == updated.hostID,
            let current = instances.first(where: { $0.matchesBinding(candidate) }),
            !agents.contains(where: { $0.agentID == current.agentID }) else { throw AgentWorkflowError("Choose a verified conversation on this Mac that isn’t already in Orbiters.") }
        let placed = try await placeAssociated(current)
        guard current.matchesBinding(placed) else { throw AgentWorkflowError("The associated Agent changed during placement.") }
        let record = OrbiterRecord(agentID: placed.agentID, binding: placed, pane: placed.workspacePane)
        updated.agents.append(record)
        try await persist(updated)
        return record.id
    }

    package func send(_ id: String) async throws {
        let record = record(forChatID: id)
        if let bot = record?.bot {
            let text = effectiveLocalDraft(for: id)
            guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
            let current = try await prepareBot(id, revision: bot.revision)
            guard effectiveLocalDraft(for: id) == text else { throw AgentWorkflowError("Your draft changed during startup. Review it before sending.") }
            try await send(id, text: text, messageID: UUID(), expected: current, consumesDraft: true, botRevision: bot.revision)
            return
        }
        let task = record?.messageIDs.isEmpty == true ? record?.creation?.vocabularyTask : nil
        try await send(id, text: effectiveLocalDraft(for: id), messageID: task?.messageID ?? UUID(), consumesDraft: true)
    }

    package func projectPane(token: UUID, resume: Bool, draft: OrbiterDraft, pluginID: String, providerID: String?, modelSelection: AgentModelSelection? = nil, reserveLaunch: () async throws -> Void) async throws -> WorkspacePaneIdentity {
        try await begin()
        defer { finishOperation() }
        guard enabled() else { throw AgentWorkflowError("Enable Orbie before delegation.") }
        if resume {
            guard let existing = try await locateCreation(token) else {
                throw AgentWorkflowError("The previous Agent launch is unconfirmed. Inspect the original tab before retrying.")
            }
            return existing
        }
        // A rejected operation has not reached launch and may safely reuse its request ID.
        try await reserveLaunch()
        return try await launch(.init(id: token, title: draft.title, directory: draft.directory, pluginID: pluginID, providerID: providerID, modelSelection: modelSelection, forkSource: nil))
    }

    /// Serialize with association and restoration so a project tab cannot
    /// become an Orbiter and bypass its draft checks during this handoff.
    package func sendToProjectAgent(_ target: AgentWorkflowInstance, text: String, messageID: UUID, parentID: UUID, newlyCreated: Bool = false, validate: @escaping @Sendable () async throws -> Void) async throws {
        try await begin()
        defer { finishOperation() }
        try await reconcile(inspect: true)
        guard
            enabled(), index?.hostID == target.hostID, !agents.contains(where: { $0.agentID == target.agentID }), record(forChatID: "\(target.hostID)/\(target.agentID.paneID)") == nil,
            let current = instances.first(where: { $0.matchesBinding(target) }),
            current.workingDirectory == target.workingDirectory, newlyCreated || !current.conversationID.isEmpty,
            current.readiness == .ready, current.capabilityIssue == nil else {
            throw AgentWorkflowError("The project Agent changed or is not ready. Check its tab before delegating.")
        }
        var message = AgentMessage(id: messageID, instance: current, text: text)
        message.delegationParentID = parentID
        try await interaction.send(message, validate: validate)
    }

    package func retryAfterResume(_ original: AgentMessage, retryID: UUID, live: AgentWorkflowInstance, claim: AgentWorkflowInputGate.Claim) async throws {
        try await retryMessage(original, retryID: retryID, live: live, claim: claim)
    }

    package func retryMessage(
        _ original: AgentMessage,
        retryID: UUID,
        live: AgentWorkflowInstance,
        claim: AgentWorkflowInputGate.Claim,
        validate: (@Sendable () async throws -> Void)? = nil
    ) async throws {
        // The vocabulary contact also lists each batch receipt. Only the executing role owns its retry.
        guard
            live.matchesConversation(original.instance), live.workingDirectory == original.instance.workingDirectory,
            let role = agents.first(where: { $0.agentID == original.agentID && $0.messageIDs.last == original.id }) else {
            throw AgentRestartError("The role or its latest message changed. Nothing was retried.")
        }
        try await send(
            role.id,
            text: original.text,
            messageID: retryID,
            expected: live,
            automaticRetryOf: original.id,
            inputClaim: claim,
            botRevision: original.botRevision,
            botTrigger: original.botTrigger,
            validate: validate
        )
    }

    /// Retries a verified Orbie-delegated project Agent task independently of whether
    /// its parent Orbie turn is still running. Never creates a new delegation link.
    package func retryDelegatedProjectMessage(
        _ original: AgentMessage,
        parentID: UUID,
        retryID: UUID,
        live: AgentWorkflowInstance,
        claim: AgentWorkflowInputGate.Claim,
        validate: @escaping @Sendable () async throws -> Void
    ) async throws {
        try await begin()
        defer { finishOperation() }
        try await reconcile(inspect: true)
        guard
            enabled(),
            index?.hostID == live.hostID,
            !agents.contains(where: { $0.agentID == live.agentID }),
            record(forChatID: "\(live.hostID)/\(live.agentID.paneID)") == nil,
            let current = instances.first(where: { $0.matchesBinding(live) }),
            current.matchesConversation(original.instance),
            current.workingDirectory == original.instance.workingDirectory,
            !current.conversationID.isEmpty,
            current.readiness == .ready,
            current.capabilityIssue == nil else {
            throw AgentWorkflowError("The delegated project Agent changed or is not ready. Nothing was retried.")
        }
        try await validate()
        var message = AgentMessage(id: retryID, instance: current, text: original.text)
        message.delegationParentID = parentID
        message.retryOf = original.id
        message.retryRootID = original.retryRootID ?? original.retryOf ?? original.id
        try await interaction.send(message, inputClaim: claim, validate: validate)
    }

    package func send(
        _ id: String,
        text: String,
        messageID: UUID,
        expected: AgentWorkflowInstance? = nil,
        expectedCreationID: UUID? = nil,
        consumesDraft: Bool = false,
        automaticRetryOf: UUID? = nil,
        inputClaim: AgentWorkflowInputGate.Claim? = nil,
        delegationParent: UUID? = nil,
        botRevision: Int? = nil,
        scheduled: Bool = false,
        botTrigger: AgentMessage.BotTrigger? = nil,
        useNativeChat: Bool = false,
        allowsFollowUp: Bool = false,
        expectedParentMessageID: UUID? = nil,
        validate: (@Sendable () async throws -> Void)? = nil
    ) async throws {
        try await begin()
        defer { finishOperation() }
        if let saved = try await interaction.store.message(messageID) {
            let owned = agents.contains { agent in
                agent.id == id && (agent.messageIDs.contains(messageID) || saved.followUpTo.map { agent.messageIDs.contains($0) } == true)
            }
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
        guard !agents.contains(where: { $0.messageIDs.contains(messageID) }) else {
            throw AgentWorkflowError("The previous submission is unconfirmed. Review it before sending again.")
        }
        try await reconcile(inspect: true)
        guard var record = agents.first(where: { $0.id == id }) else { throw AgentWorkflowError("Orbiter not found.") }
        if let expectedCreationID, record.creation?.id != expectedCreationID {
            throw AgentWorkflowError("The Orbiter binding changed. Reload before sending.")
        }
        let previousRetry: AgentMessage? = if let automaticRetryOf {
            try await interaction.store.message(automaticRetryOf)
        } else {
            nil
        }
        let resolvedRetryRootID: UUID? = if let previousRetry {
            try await interaction.store.retryRoot(of: previousRetry)?.root.id ?? previousRetry.retryRootID ?? previousRetry.retryOf ?? previousRetry.id
        } else {
            automaticRetryOf
        }
        let scheduledRun = scheduled || (resolvedRetryRootID != nil && record.scheduledMessageID == resolvedRetryRootID)
        if let bot = record.bot {
            guard botRevision == bot.revision else { throw AgentWorkflowError("Settings changed. Refresh the Bot before sending.") }
            if scheduledRun {
                guard
                    record.scheduledMessageID == (resolvedRetryRootID ?? messageID),
                    bot.effectiveState == .active,
                    record.scheduledManualTrigger == true || bot.schedule.frequency != .manual,
                    effectiveLocalDraft(for: id).isEmpty,
                    !hasLocalAttachments(for: id),
                    !hasUnconfirmedLocalAttempt(for: id) else {
                    throw AgentWorkflowError("Schedule changed or a draft is pending. Skipped this run.")
                }
            }
            if automaticRetryOf == nil {
                try await checkBotIdle(record)
            }
        }
        let isVocabularyFirst = record.messageIDs.isEmpty && record.creation?.vocabularyTask != nil
        if isVocabularyFirst, let task = record.creation?.vocabularyTask {
            guard messageID == task.messageID, text == VocabularyOrbiterTask.prompt else {
                throw AgentWorkflowError("This built-in task has a fixed initial message. Start a new collection for different words or instructions.")
            }
        }
        guard let current = currentInstance(record) else {
            throw AgentWorkflowError(availability(record) ?? "Orbiter not found.")
        }
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        guard consumesDraft || automaticRetryOf != nil || text.utf8.count <= OrbieChatWire.maximumInputBytes else { throw AgentWorkflowError("Enter a message no larger than 32 KB.") }
        if let expected {
            guard current.matchesExpectedSendTarget(expected) else {
                throw AgentWorkflowError("The Orbiter conversation changed. Refresh before sending.")
            }
        }
        if let parentID = expectedParentMessageID {
            guard allowsFollowUp, delegationParent == nil, automaticRetryOf == nil, !isVocabularyFirst else {
                throw AgentWorkflowError("Follow-ups are only allowed for explicit interactive messages.")
            }
            if let block = roleAvailability(record) {
                throw AgentWorkflowError(block)
            }
            guard
                !current.conversationID.isEmpty,
                record.messageIDs.last == parentID,
                try await interaction.store.followUpParent(for: current.agentID, following: current)?.id == parentID else {
                throw AgentWorkflowError("The previous message finished or cannot take follow-ups. Refresh before sending.")
            }
            guard current.readiness == .busy else {
                throw AgentWorkflowError("The previous message is no longer running. Refresh before sending.")
            }
            var followUp = AgentMessage(id: messageID, instance: current, text: text, botRevision: record.bot?.revision)
            followUp.chatDelivery = .followUp
            followUp.followUpTo = parentID
            followUp.prompt = text
            try await interaction.send(followUp, inputClaim: inputClaim, useNativeChat: useNativeChat && current.pluginID == "codex", validate: validate)
            return
        }
        let nativeCodex = useNativeChat && !isVocabularyFirst && delegationParent == nil && current.pluginID == "codex"
        if nativeCodex {
            if let block = roleAvailability(record) {
                throw AgentWorkflowError(block)
            }
            if let issue = occupancy[current.agentID] {
                throw AgentWorkflowError(issue)
            }
        } else if let issue = availability(record) {
            throw AgentWorkflowError(issue)
        }
        if delegationParent != nil {
            guard let expected, expected.matchesBinding(current) else { throw AgentWorkflowError("The delegated Agent process or conversation changed.") }
            if hasUnconfirmedLocalAttempt(for: id) {
                throw AgentWorkflowError("Review the unconfirmed Orbiter send before delegating.")
            }
            let currentDraft = effectiveLocalDraft(for: id)
            let hasAttachments = hasLocalAttachments(for: id)
            if consumesDraft {
                guard record.messageIDs.isEmpty, record.creation?.delegatedMessageID == messageID, currentDraft == text, !hasAttachments else {
                    throw AgentWorkflowError("The first Orbiter draft changed. Nothing was sent.")
                }
            } else if !currentDraft.isEmpty || hasAttachments {
                throw AgentWorkflowError("Review the unsent Orbiter draft before delegating.")
            }
        }
        if let automaticRetryOf {
            guard record.messageIDs.last == automaticRetryOf else { throw AgentWorkflowError("A newer Orbiter message replaced the failed request. Nothing was retried.") }
            guard
                effectiveLocalDraft(for: id).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                !hasLocalAttachments(for: id),
                !hasUnconfirmedLocalAttempt(for: id) else {
                throw AgentWorkflowError("This Orbiter has an unsent draft or pending attempt. Review it before retrying.")
            }
        }
        var instructions = record.contextForBot(scheduled: scheduledRun)
        if let botID = record.vocabularyBotID {
            guard let owner = agents.first(where: { $0.bot?.id == botID }), owner.bot?.effectiveState == .active else {
                throw AgentWorkflowError("The original Vocabulary Assistant is inactive or unavailable. Enable it before retrying this collection.")
            }
            if automaticRetryOf == nil {
                try await checkBotIdle(owner)
            }
            guard effectiveLocalDraft(for: owner.id).isEmpty, !hasLocalAttachments(for: owner.id), !hasUnconfirmedLocalAttempt(for: owner.id), availability(owner) == nil else {
                throw AgentWorkflowError("The Vocabulary Assistant has pending input.")
            }
        }
        if record.bot?.kind == .vocabulary, !scheduledRun, delegationParent == nil {
            instructions += try await directVocabularyContext(
                record: &record,
                text: text,
                id: messageID,
                retryOf: automaticRetryOf,
                sourceRootID: resolvedRetryRootID
            )
        }
        var message = AgentMessage(id: messageID, instance: current, text: text, instructions: instructions, botRevision: record.bot?.revision)
        if let botTrigger {
            message.botTrigger = botTrigger
        } else if scheduledRun {
            message.botTrigger = record.scheduledManualTrigger == true ? .manualRun : .scheduled
        }
        message.delegationParentID = delegationParent ?? previousRetry?.delegationParentID
        message.retryOf = automaticRetryOf
        message.retryRootID = resolvedRetryRootID
        if allowsFollowUp, delegationParent == nil, automaticRetryOf == nil, !isVocabularyFirst {
            message.allowsFollowUp = true
        }
        if automaticRetryOf != nil, await interaction.store.isWriteRevoked(message.id) {
            throw AgentMessageStore.WriteRevokedError()
        }
        record.messageIDs.append(message.id)
        if
            let botID = record.vocabularyBotID, var updated = index,
            let owner = updated.agents.firstIndex(where: { $0.bot?.id == botID }),
            let batch = updated.agents.firstIndex(where: { $0.id == id }) {
            updated.agents[owner].messageIDs.append(message.id)
            updated.agents[batch] = record
            try await persist(updated)
        } else {
            try await replace(record)
        }
        do {
            try await interaction.send(message, inputClaim: inputClaim, useNativeChat: nativeCodex, validate: validate)
        } catch is AgentMessageStore.WriteRevokedError {
            if var updated = index, (try? await interaction.store.message(message.id)) == nil {
                if let batch = updated.agents.firstIndex(where: { $0.id == id }) {
                    updated.agents[batch].messageIDs.removeAll { $0 == message.id }
                }
                if let botID = record.vocabularyBotID, let owner = updated.agents.firstIndex(where: { $0.bot?.id == botID }) {
                    updated.agents[owner].messageIDs.removeAll { $0 == message.id }
                }
                try? await persist(updated)
            }
            throw AgentMessageStore.WriteRevokedError()
        }
        if
            scheduledRun,
            record.scheduleIssue != nil,
            let saved = try await interaction.store.message(message.id),
            saved.status == .awaitingAcceptance || saved.status == .running || saved.status == .succeeded {
            record.scheduleIssue = nil
            try await replace(record)
        }
        if consumesDraft, try await interaction.store.message(message.id)?.status != .failed {
            if drafts[id] == text {
                drafts[id] = ""
            }
            localDraftAccess?.consumeInitial(id, text)
        }
        try await reconcile(inspect: false)
    }

    package func vocabularyResult(_ id: String, messageID: UUID) async throws -> VocabularyCollection {
        try await begin()
        defer { finishOperation() }
        let notReady = AgentWorkflowError("Wait for this vocabulary preset's verified successful message before applying its result.")
        guard
            let record = record(forChatID: id), let creation = record.creation,
            creation.vocabularyTask?.messageID == messageID, record.messageIDs.contains(messageID),
            var message = try await interaction.store.message(messageID) else { throw notReady }
        // Automatic recovery keeps the preset's original request ID across multi-hop retries.
        let chain = try await interaction.store.verifiedRetryChain(of: message)
        guard
            !chain.inProgress,
            !chain.failedLink,
            chain.hops.allSatisfy({ record.messageIDs.contains($0.id) }) else { throw notReady }
        message = chain.latest
        guard message.verifiedBotReply != nil else { throw notReady }
        return try await store.vocabularyProposal(creation)
    }

    package func stopWaiting(_ message: AgentMessage) async throws {
        if index == nil, !isBusy {
            try await loadIndex()
        }
        guard agents.contains(where: { $0.messageIDs.contains(message.id) }) else { throw AgentWorkflowError("Message not found.") }
        try await interaction.stopWaiting(message.id)
        if !isBusy, (try? await begin()) != nil {
            defer { finishOperation() }
            await refreshContents(inspect: false)
        }
    }

    package func restoreOriginalConversation(_ id: String) async throws {
        try await begin()
        defer { finishOperation() }
        guard var record = agents.first(where: { $0.id == id }), let agentID = record.agentID, let recovery else { throw AgentWorkflowError("No recovery target is available.") }
        guard record.bot == nil || record.bot?.effectiveState == .active else { throw AgentWorkflowError("Enable this Orbiter in Manage Orbiters before restoring its execution.") }
        guard currentInstance(record) == nil else { return }
        let restored: AgentWorkflowInstance
        do { restored = try await recovery.restore(agentID) } catch is AgentRoleRecovery.Starting {
            restoringAgents.insert(agentID)
            return
        }
        record.agentID = restored.agentID
        record.binding = restored
        record.pane = restored.workspacePane
        record.retainChatID(id)
        record.draft = drafts[id] ?? record.draft
        try await replace(record, previousID: id)
        remapRestoredAgent(from: agentID, to: record)
        try await reconcile(inspect: true)
    }

    private func remapRestoredAgent(from old: AgentID, to record: OrbiterRecord) {
        closedAgents.remove(old)
        restoringAgents.remove(old)
        recoveryIssues[old] = nil
        let oldKey = OrbiterRecord(agentID: old).id
        guard record.bot == nil, record.id != oldKey else { return }
        drafts[record.id] = drafts.removeValue(forKey: oldKey) ?? record.draft
        localDraftAccess?.migrateKey(oldKey, record.id)
        if historyChatID == oldKey {
            historyChatID = record.id
        }
    }

    package var historyChatID: String? {
        didSet {
            if historyChatID != oldValue {
                historyEndID = nil
                historyPage = AgentMessagePage()
            }
        }
    }

    package func reconcile(inspect: Bool) async throws {
        try await loadIndex()
        guard var updated = index else { return }
        var restoredAgents: [(AgentID, OrbiterRecord)] = []
        var refreshedOccupancy: [AgentID: String] = [:]
        var refreshedMessages: [AgentMessage] = []
        for i in updated.agents.indices {
            var record = updated.agents[i]
            let oldKey = record.id
            if inspect, record.pane == nil, let creation = record.creation {
                record.pane = try await locateCreation(creation.id)
                record.agentID = record.pane.map { AgentID(hostID: updated.hostID, paneID: $0.paneID) }
                record.retainChatID(oldKey)
                if record.id != oldKey {
                    drafts[record.id] = drafts.removeValue(forKey: oldKey)
                    localDraftAccess?.migrateKey(oldKey, record.id)
                }
            }
            if inspect, let id = record.agentID, let recovery {
                restoringAgents.remove(id)
                recoveryIssues[id] = nil
                closedAgents.remove(id)
                do {
                    if try await recovery.isClosed(id) {
                        closedAgents.insert(id)
                    }
                    if let restored = try await recovery.checkPendingRestore(id) {
                        record.agentID = restored.agentID
                        record.binding = restored
                        record.pane = restored.workspacePane
                        record.retainChatID(oldKey)
                        record.draft = drafts[oldKey] ?? record.draft
                        restoredAgents.append((id, record))
                    }
                } catch is AgentRoleRecovery.Starting {
                    restoringAgents.insert(id)
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    recoveryIssues[id] = error.localizedDescription
                }
            }
            updated.agents[i] = record
        }
        try await persist(updated)
        for (id, record) in restoredAgents {
            remapRestoredAgent(from: id, to: record)
        }
        instances = try await interaction.catalog.snapshot(refresh: inspect)
        for i in updated.agents.indices {
            var record = updated.agents[i]
            if let current = currentInstance(record) {
                if inspect {
                    try await recovery?.confirmResume(current)
                }
                record.binding = current
                record.pane = current.workspacePane
                refreshedOccupancy[current.agentID] = try await interaction.availability(current.agentID)
            }
            let recent = try await interaction.store.messages(record.messageIDs, limit: 3)
            if record.bot != nil {
                // Always resolve scheduled Bot outcome through settledBotResult so multi-hop
                // retries (>3 messages) are never truncated and in-progress/checking failures
                // are not prematurely finalized.
                let settledScheduled: AgentMessage? = if let scheduledID = record.scheduledMessageID, record.messageIDs.contains(scheduledID) {
                    try await interaction.store.settledBotResult(scheduledID)
                } else {
                    nil
                }
                var settledRecent: [AgentMessage] = []
                for item in recent {
                    if let scheduledID = record.scheduledMessageID {
                        let belongsToScheduled = if item.id == scheduledID {
                            true
                        } else {
                            (try? await interaction.store.isRetryDescendant(item, of: scheduledID)) == true
                        }
                        if belongsToScheduled {
                            continue
                        }
                    }
                    if let settled = try await interaction.store.settledBotResult(item.id) {
                        settledRecent.append(settled)
                    }
                }
                record.updateBotResults(settledRecent, settledScheduled: settledScheduled)
                if record.directCollection != nil {
                    try await finishCollection(&record)
                }
            }
            refreshedMessages += recent
            if historyChatID == record.id {
                let page = try await interaction.store.page(record.messageIDs, endingAt: historyEndID)
                if historyChatID == record.id {
                    historyPage = page
                }
            }
            updated.agents[i] = record
        }
        try await persist(updated)
        occupancy = refreshedOccupancy
        messages = refreshedMessages
    }

    package func replace(_ record: OrbiterRecord, previousID: String? = nil) async throws {
        guard var updated = index, let i = updated.agents.firstIndex(where: { $0.id == (previousID ?? record.id) }) else { throw AgentWorkflowError("Orbiter not found.") }
        updated.agents[i] = record
        try await persist(updated)
    }

    package func persist(_ value: OrbiterIndex) async throws {
        var updated = value
        updated.draft = draft
        for i in updated.agents.indices {
            updated.agents[i].draft = drafts[updated.agents[i].id] ?? updated.agents[i].draft
        }
        if updated != index {
            try await store.save(updated)
            index = updated
        }
    }

    package func begin() async throws {
        try Task.checkCancellation()
        guard !isBusy else { throw AgentWorkflowError("An Orbiter operation is already in progress.") }
        // Reserve the action before waiting so the next poll cannot overtake it.
        isBusy = true
        if isUpdating {
            await withCheckedContinuation { updateWaiter = $0 }
        }
        if Task.isCancelled {
            finishOperation()
            throw CancellationError()
        }
    }

    private func finishUpdate() {
        isUpdating = false
        updateWaiter?.resume()
        updateWaiter = nil
        scheduleDraftSave()
    }

    package func finishOperation() {
        isBusy = false
        scheduleDraftSave()
    }

    private func scheduleDraftSave() {
        guard !isBusy, draftSaveRequested else { return }
        draftSaveRequested = false
        Task { [weak self] in await self?.saveDrafts() }
    }
}
