import CryptoKit
import CtrlxCore
import CtrlxNetworking
import CtrlxServerCore
import Foundation

/// Shared UI services remain the only writers and execution authorities.
@MainActor
final package class OrbieManagementService {
    package var dispatching: Set<UUID> = []
    package let orbiters: OrbiterService
    package let interaction: AgentMessageService
    private let workflows: () -> AgentWorkflowService?
    private let schedules: () -> AgentScheduleService?
    private let homeDirectory: () -> String
    private let engines: (OrbieEnginesQuery) async throws -> JSONValue
    package let validateLaunchModel: (String, String?, String?, AgentModelSelection) async throws -> AgentModelSelection
    private let open: (String) async throws -> Void
    private let vocabulary: PersonalVocabularyClient

    package init(
        orbiters: OrbiterService,
        interaction: AgentMessageService,
        workflows: @escaping () -> AgentWorkflowService?,
        schedules: @escaping () -> AgentScheduleService? = { nil },
        vocabulary: PersonalVocabularyClient = .liveValue,
        homeDirectory: @escaping () -> String = { FileManager.default.homeDirectoryForCurrentUser.path },
        engines: @escaping (OrbieEnginesQuery) async throws -> JSONValue = { _ in .array([]) },
        validateLaunchModel: @escaping (String, String?, String?, AgentModelSelection) async throws -> AgentModelSelection = { _, _, _, selection in selection },
        open: @escaping (String) async throws -> Void = { _ in throw AgentWorkflowError("Open is unavailable.") }
    ) {
        self.orbiters = orbiters
        self.interaction = interaction
        self.workflows = workflows
        self.schedules = schedules
        self.vocabulary = vocabulary
        self.homeDirectory = homeDirectory
        self.engines = engines
        self.validateLaunchModel = validateLaunchModel
        self.open = open
    }

    package var orbieDirectoryPath: String {
        orbiters.store.paths.orbieDirectory.path
    }

    package func validateNonOrbieLaunchDirectory(_ directory: String, roleName: String? = nil) throws {
        try OrbieDirectoryGuard.validateNonOrbieLaunchDirectory(
            directory,
            orbieDirectory: orbieDirectoryPath,
            homeDirectory: homeDirectory(),
            roleName: roleName
        )
    }

    package func handle(_ request: JSONRPCRequest, caller: AgentWorkflowInstance) async throws -> [String: JSONValue] {
        let p = request.params
        switch request.method {
        case "orbie.agents.delegate": return try await delegate(p, caller: caller)
        case "orbie.vocabulary.preset":
            try OrbieAPIParameters.only(p, [])
            try await orbiters.loadIndex()
            return try ["enabled": .bool(orbiters.vocabularyBot != nil), "botID": orbiters.vocabularyBot.map { .string($0.id) } ?? .null, "id": .string(VocabularyOrbiterTask.presetID), "version": .int(1), "title": .string(VocabularyOrbiterTask.title), "instructions": .string(VocabularyOrbiterTask.instructions), "inputExample": OrbieAPIParameters.encode(VocabularyOrbiterInput(sourceID: "explicit-selection-id", terms: ["Orbie", "欧比"], aliases: ["欧比": "Orbie"])), "outputs": .array([.string("COLLECTION.json"), .string("RESULT.md")])]
        case "orbie.vocabulary.collect":
            try OrbieAPIParameters.only(p, ["requestID", "messageID", "pluginID", "providerID", "input"])
            guard let value = p["input"] else { throw VocabularyError("Expected explicit vocabulary input.") }
            guard p["providerID"] == nil || p["providerID"]?.stringValue != nil else { throw AgentWorkflowError("Expected a Provider ID string.") }
            let data = try JSONEncoder().encode(value)
            guard data.count <= 32_000 else { throw VocabularyError("Vocabulary input exceeds 32 KB.") }
            let input = try JSONDecoder().decode(VocabularyOrbiterInput.self, from: data)
            let task = try VocabularyOrbiterTask(messageID: OrbieAPIParameters.uuid(p, "messageID"), input: input)
            let draft = try OrbiterDraft(id: OrbieAPIParameters.uuid(p, "requestID"))
            let id = try await orbiters.create(pluginID: OrbieAPIParameters.string(p, "pluginID"), providerID: p["providerID"]?.stringValue, configuration: draft, reuseCreation: true, vocabularyTask: task)
            guard let record = orbiters.record(forChatID: id) else { throw AgentWorkflowError("Vocabulary Orbiter was not found after creation.") }
            let previous = try await interaction.store.message(task.messageID)
            if previous != nil || orbiters.availability(record) == nil {
                let expected = previous?.instance ?? orbiters.currentInstance(record)
                try await orbiters.send(id, text: VocabularyOrbiterTask.prompt, messageID: task.messageID, expected: expected, consumesDraft: true)
            }
            let saved = try await interaction.store.message(task.messageID)
            let issue = saved == nil ? orbiters.availability(record) : saved?.issue
            return try ["id": .string(id), "botID": orbiters.vocabularyBot.map { .string($0.id) } ?? .null, "presetID": .string(VocabularyOrbiterTask.presetID), "messageID": .string(task.messageID.uuidString), "message": saved.map { try OrbieAPIParameters.encode(OrbieMessageSummary($0)) } ?? .null, "issue": issue.map(JSONValue.string) ?? .null]
        case "orbie.vocabulary.applyResult":
            try OrbieAPIParameters.only(p, ["id", "messageID"])
            let proposal = try await orbiters.vocabularyResult(OrbieAPIParameters.string(p, "id"), messageID: OrbieAPIParameters.uuid(p, "messageID"))
            return try ["vocabulary": OrbieAPIParameters.encode(await vocabulary.apply(proposal))]
        case "orbie.vocabulary.show":
            try OrbieAPIParameters.only(p, [])
            return try ["vocabulary": OrbieAPIParameters.encode(await vocabulary.read())]
        case "orbie.vocabulary.snapshot":
            try OrbieAPIParameters.only(p, ["directory"])
            let context: VoiceInputContextSnapshot?
            if let directory = p["directory"] {
                guard let path = directory.stringValue, path.hasPrefix("/"), path.utf8.count <= 4_096, !path.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else { throw VocabularyError("Use an absolute project directory.") }
                context = .init(paneMetadata: ["Current path: \(path)"])
            } else {
                context = nil
            }
            return try ["snapshot": OrbieAPIParameters.encode(VoiceInputVocabulary.snapshot(context: context, personal: await vocabulary.read()))]
        case "orbie.engines":
            try OrbieAPIParameters.only(p, ["includeModels", "pluginID", "providerID", "refresh"])
            guard
                ["includeModels", "refresh"].allSatisfy({ p[$0] == nil || p[$0]?.boolValue != nil }),
                ["pluginID", "providerID"].allSatisfy({ p[$0] == nil || p[$0]?.stringValue != nil }) else {
                throw AgentWorkflowError("Expected optional boolean includeModels/refresh and string pluginID/providerID.")
            }
            let pluginID = p["pluginID"]?.stringValue
            let providerID = p["providerID"]?.stringValue
            if let pluginID, pluginID.isEmpty {
                throw AgentWorkflowError("Expected a nonempty pluginID.")
            }
            if let providerID, providerID.isEmpty || pluginID == nil {
                throw AgentWorkflowError("Specify pluginID alongside a nonempty providerID.")
            }
            let refresh = p["refresh"]?.boolValue ?? false
            let includeModels = (p["includeModels"]?.boolValue ?? false) || refresh
            let query = OrbieEnginesQuery(includeModels: includeModels, pluginID: pluginID, providerID: providerID, refresh: refresh)
            return try await [
                "engines": engines(query),
                "hostID": .string(caller.hostID.uuidString),
                "homeDirectory": .string(homeDirectory()),
                "botVersion": .int(1),
                "workflowResultVersion": .int(1),
                "modelLaunchVersion": .int(1),
            ]
        case "orbie.agents.create":
            try OrbieAPIParameters.only(p, ["requestID", "title", "directory", "goal", "pluginID", "providerID", "model", "effort"])
            guard p["providerID"] == nil || p["providerID"]?.stringValue != nil else { throw AgentWorkflowError("Expected a Provider ID string.") }
            let pluginID = try OrbieAPIParameters.string(p, "pluginID")
            let providerID = p["providerID"]?.stringValue
            let rawModelSelection = try parseRawLaunchModelSelection(p)
            let draft = try OrbiterDraft(id: OrbieAPIParameters.uuid(p, "requestID"), title: OrbieAPIParameters.string(p, "title"), goal: OrbieAPIParameters.string(p, "goal"), directory: OrbieAPIParameters.string(p, "directory"))
            let resolvedDirectory = resolvedLaunchDirectory(draft.directory)
            let id = try await orbiters.create(
                pluginID: pluginID,
                providerID: providerID,
                requestedModelSelection: rawModelSelection,
                resolveModelSelection: {
                    guard let rawModelSelection else { return nil }
                    return try await self.validateLaunchModel(pluginID, providerID, resolvedDirectory, rawModelSelection)
                },
                configuration: draft,
                reuseCreation: true,
                homeDirectory: homeDirectory()
            )
            return ["id": .string(id), "requestID": .string(draft.id.uuidString), "sent": .bool(false)]
        case "orbie.agents.fork":
            try OrbieAPIParameters.only(p, ["requestID", "title", "directory", "id", "conversationID", "runtimeID"])
            let destination = try OrbiterDraft(id: OrbieAPIParameters.uuid(p, "requestID"), title: OrbieAPIParameters.string(p, "title"), directory: OrbieAPIParameters.string(p, "directory"))
            let id = try await orbiters.forkForOrbie(
                destination, caller: caller.agentID, sourceID: OrbieAPIParameters.string(p, "id"),
                conversationID: OrbieAPIParameters.string(p, "conversationID"), runtimeID: OrbieAPIParameters.string(p, "runtimeID")
            )
            return ["id": .string(id), "requestID": .string(destination.id.uuidString), "sent": .bool(false)]
        case "orbie.agents.associate":
            try OrbieAPIParameters.only(p, ["id", "conversationID", "runtimeID"])
            let id = try OrbieAPIParameters.string(p, "id")
            let instances = try await interaction.catalog.snapshot(refresh: true)
            guard let candidate = instances.first(where: { id == "\($0.hostID.uuidString)/\($0.agentID.paneID.uuidString)" }), candidate.agentID != caller.agentID else { throw AgentWorkflowError("Choose an Agent from discover on this Host.") }
            try expected(p, candidate)
            await orbiters.refresh()
            if let existing = orbiters.agents.first(where: { $0.agentID == candidate.agentID }) {
                return ["id": .string(existing.id)]
            }
            return try ["id": .string(await orbiters.associate(candidate))]
        case "orbie.agents.send",
             "orbie.agents.restore",
             "orbie.agents.stopWaiting",
             "orbie.agents.open":
            let keys: Set<String> = request.method == "orbie.agents.send" ? ["id", "messageID", "text", "conversationID", "runtimeID"] : request.method == "orbie.agents.stopWaiting" ? ["id", "messageID"] : ["id"]
            try OrbieAPIParameters.only(p, keys)
            await orbiters.refresh()
            guard let record = try orbiters.record(forChatID: OrbieAPIParameters.string(p, "id")) else { throw AgentWorkflowError("Choose an associated Agent from agents list.") }
            switch request.method {
            case "orbie.agents.restore":
                try await orbiters.restoreOriginalConversation(record.id)
                return ["id": .string(orbiters.record(forChatID: record.id)?.id ?? record.id), "sent": .bool(false)]
            case "orbie.agents.open":
                try await open(record.id)
                return ["id": .string(record.id)]
            case "orbie.agents.stopWaiting":
                let id = try OrbieAPIParameters.uuid(p, "messageID")
                guard record.messageIDs.contains(id), let message = try await interaction.store.message(id) else { throw AgentWorkflowError("Message not found in this Agent.") }
                let chain = try await interaction.store.verifiedRetryChain(of: message)
                guard !chain.failedLink else { throw AgentWorkflowError("This request's retry history could not be verified.") }
                let latest = chain.latest
                guard record.messageIDs.contains(latest.id) else { throw AgentWorkflowError("Message not found in this Agent.") }
                try await orbiters.stopWaiting(latest)
                return ["messageID": .string(latest.id.uuidString), "nativeAgentStopped": .bool(false)]
            default:
                let id = try OrbieAPIParameters.uuid(p, "messageID")
                let text = try OrbieAPIParameters.string(p, "text")
                guard record.bot?.kind != .vocabulary else {
                    throw AgentWorkflowError("Use vocabulary collect with explicit input for the Vocabulary Assistant.")
                }
                // A lost response is reconciled before requiring the Agent to be idle.
                let instance: AgentWorkflowInstance
                let retry = record.messageIDs.contains(id)
                if record.messageIDs.contains(id), let saved = try await interaction.store.message(id) {
                    instance = saved.instance
                } else if let current = orbiters.currentInstance(record) {
                    instance = current
                } else {
                    throw AgentWorkflowError("Restore the original Agent conversation before sending.")
                }
                try expected(p, instance, allowsEmptyConversation: instance.conversationID.isEmpty || retry)
                try await orbiters.send(record.id, text: text, messageID: id, expected: instance, botRevision: record.bot?.revision)
                let saved = try await interaction.store.message(id)
                return try ["messageID": .string(id.uuidString), "message": saved.map { try OrbieAPIParameters.encode(OrbieMessageSummary($0)) } ?? .null]
            }
        case "orbie.schedules.list",
             "orbie.schedules.show",
             "orbie.schedules.history",
             "orbie.schedules.create",
             "orbie.schedules.update",
             "orbie.schedules.enable",
             "orbie.schedules.disable",
             "orbie.schedules.delete",
             "orbie.schedules.run_now":
            return try await handleOrbieSchedule(request, caller: caller)
        default:
            return try await controlWorkflow(request, caller: caller)
        }
    }

    package func resolvedLaunchDirectory(_ directory: String?) -> String? {
        guard let trimmed = directory?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return RoomDirectoryPath.expanded(trimmed, hostHome: homeDirectory()) ?? trimmed
    }

    package func resolvedLaunchModelSelection(
        _ p: [String: JSONValue],
        pluginID: String,
        providerID: String?,
        workingDirectory: String? = nil
    ) async throws -> AgentModelSelection? {
        guard let raw = try parseRawLaunchModelSelection(p) else { return nil }
        return try await validateLaunchModel(pluginID, providerID, resolvedLaunchDirectory(workingDirectory), raw)
    }

    package func parseRawLaunchModelSelection(_ p: [String: JSONValue]) throws -> AgentModelSelection? {
        guard p["model"] == nil || p["model"]?.stringValue != nil, p["effort"] == nil || p["effort"]?.stringValue != nil else {
            throw AgentWorkflowError("Expected string values for model and effort.")
        }
        let model = p["model"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
        let effort = p["effort"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
        if effort != nil, model == nil || model?.isEmpty == true {
            throw AgentWorkflowError("Specify model alongside effort.")
        }
        guard let model else { return nil }
        guard !model.isEmpty, effort == nil || effort?.isEmpty == false else {
            throw AgentWorkflowError("Use nonempty model and effort values.")
        }
        return AgentModelSelection(model: model, effort: effort)
    }

    package func expected(_ p: [String: JSONValue], _ instance: AgentWorkflowInstance, allowsEmptyConversation: Bool = false) throws {
        guard
            let conversation = p["conversationID"]?.stringValue,
            conversation == instance.conversationID && (!conversation.isEmpty || allowsEmptyConversation) || (allowsEmptyConversation && conversation.isEmpty),
            try OrbieAPIParameters.string(p, "runtimeID") == instance.processRuntimeID else { throw AgentWorkflowError("The Agent process or conversation changed. Refresh before sending or associating.") }
    }

    private func controlWorkflow(_ request: JSONRPCRequest, caller: AgentWorkflowInstance) async throws -> [String: JSONValue] {
        guard let service = workflows() else { throw AgentWorkflowError("Workflows are unavailable.") }
        let p = request.params
        if request.method == "orbie.workflows.backgroundResult" {
            try OrbieAPIParameters.only(p, ["runID", "invocationID", "offset"])
            let runID = try OrbieAPIParameters.uuid(p, "runID")
            let invocationID = try OrbieAPIParameters.uuid(p, "invocationID")
            let offset = p["offset"]?.intValue ?? 0
            let response = try await service.handle(
                .init(.backgroundResult(runID: runID, invocationID: invocationID, offset: offset)),
                operatorName: "Orbie"
            )
            return try [
                "backgroundResult": response.backgroundResult.map(OrbieAPIParameters.encode) ?? .null,
                "text": response.text.map(OrbieAPIParameters.encode) ?? .null,
            ]
        }
        if request.method == "orbie.workflows.validate" || request.method == "orbie.workflows.save" {
            try OrbieAPIParameters.only(p, request.method == "orbie.workflows.save" ? ["definition", "revision", "clearWorkingDirectory"] : ["definition", "revision"])
            guard let value = p["definition"] else { throw AgentWorkflowError("Expected a workflow definition.") }
            let decodedDefinition = try JSONDecoder().decode(AgentWorkflowDefinition.self, from: JSONEncoder().encode(value))
            let (definition, clearedByBlank) = decodedDefinition.normalizingWorkingDirectoryForSave()
            guard definition.hostID == caller.hostID else { throw AgentWorkflowError("The definition belongs to another Host.") }
            guard !AgentWorkflowScenario.isBuiltInDefinitionID(definition.id), definition.isBuiltIn != true else {
                throw AgentWorkflowError("Built-in workflow configurations are read-only. Duplicate or create a new configuration with a fresh UUID.")
            }
            if request.method == "orbie.workflows.validate" {
                try AgentWorkflowWire.validate(definition)
                try validateStaticWorkflowLaunchDirectories(definition, checkExplicitTargetDirectory: true)
                return try ["valid": .bool(true), "definition": OrbieAPIParameters.encode(AgentWorkflowDefinitionSummary(definition))]
            }
            guard p["revision"] == nil || p["revision"]?.intValue != nil else { throw AgentWorkflowError("Expected an integer revision.") }
            let explicitClearFlag: Bool?
            if let rawClear = p["clearWorkingDirectory"], rawClear != .null {
                guard let flag = rawClear.boolValue else { throw AgentWorkflowError("Expected a boolean clearWorkingDirectory.") }
                explicitClearFlag = flag
            } else {
                explicitClearFlag = nil
            }
            guard !(explicitClearFlag == true && definition.workingDirectory != nil) else {
                throw AgentWorkflowError("Cannot both set and clear a workflow target working folder.")
            }
            let explicitNullInJSON = if case let .object(defObj) = value, defObj["workingDirectory"] == .null {
                true
            } else {
                false
            }
            let clearWorkingDirectory: Bool? = (explicitClearFlag == true || explicitNullInJSON || clearedByBlank) ? true : nil
            let expectedRevision = p["revision"]?.intValue
            if expectedRevision == nil || definition.workingDirectory != nil || clearWorkingDirectory == true {
                try AgentWorkflowWire.validate(definition)
            }
            let preSaveSnapshot = try await service.snapshot()
            var effectiveForDirectoryCheck = definition
            if
                expectedRevision != nil, effectiveForDirectoryCheck.workingDirectory == nil, clearWorkingDirectory != true,
                let existingDefinition = preSaveSnapshot.definitions.first(where: { $0.id == definition.id }) {
                effectiveForDirectoryCheck.workingDirectory = existingDefinition.workingDirectory
            }
            try validateStaticWorkflowLaunchDirectories(
                effectiveForDirectoryCheck,
                checkExplicitTargetDirectory: definition.workingDirectory != nil
            )
            let saved = try await service.save(definition, expectedRevision: expectedRevision, clearWorkingDirectory: clearWorkingDirectory)
            return try ["definition": OrbieAPIParameters.encode(AgentWorkflowDefinitionSummary(saved))]
        }
        try OrbieAPIParameters.only(p, request.method == "orbie.workflows.start" ? ["id", "revision", "requestID", "expiresAt", "initialInput", "roleBindings", "roleLaunchSpecs", "parentMessageID", "summarize", "notify", "allowDirectoryMismatch", "presetOptions", "commit", "acceptance", "publish", "requiresArtifacts", "maximumRounds", "roomID"] : ["id", "revision", "requestID", "expiresAt"])
        let id = try OrbieAPIParameters.uuid(p, "id")
        guard let revision = p["revision"]?.intValue, revision >= 1 else { throw AgentWorkflowError("Use the latest revision from workflows show or run.") }
        let run: AgentWorkflowRun
        switch request.method {
        case "orbie.workflows.start":
            let requestID = try OrbieAPIParameters.uuid(p, "requestID")
            guard let expires = p["expiresAt"]?.stringValue.flatMap({ ISO8601DateFormatter().date(from: $0) }) else { throw AgentWorkflowError("Provide an explicit ISO-8601 authorization expiry.") }
            if let rawAllow = p["allowDirectoryMismatch"], rawAllow != .null {
                guard let flag = rawAllow.boolValue else { throw AgentWorkflowError("Expected a boolean allowDirectoryMismatch.") }
                if flag {
                    throw AgentWorkflowError("Cross-directory workflow execution is no longer supported. All participating Agents on the same Host must use the same working directory.")
                }
            }
            let allowDirectoryMismatch: Bool? = nil
            let hasNestedPresetOptions = p["presetOptions"] != nil && p["presetOptions"] != .null
            let topLevelOptionKeys = ["commit", "acceptance", "publish", "requiresArtifacts"]
            let hasFlatPresetOption = (topLevelOptionKeys + ["maximumRounds"]).contains {
                p[$0] != nil && p[$0] != .null
            }
            if hasNestedPresetOptions, hasFlatPresetOption {
                throw AgentWorkflowError(
                    "Specify either presetOptions or top-level preset option flags (commit, acceptance, publish, requiresArtifacts, maximumRounds), not both."
                )
            }
            let presetOptions: AgentWorkflowPresetOptions?
            if let rawOptions = p["presetOptions"], rawOptions != .null {
                guard case let .object(dict) = rawOptions else {
                    throw AgentWorkflowError("Expected a JSON object for presetOptions.")
                }
                let allowedKeys: Set<String> = ["commit", "acceptance", "publish", "requiresArtifacts", "maximumRounds"]
                let unknownKeys = Set(dict.keys).subtracting(allowedKeys)
                guard unknownKeys.isEmpty else {
                    throw AgentWorkflowError("Unknown presetOptions key(s): \(unknownKeys.sorted().joined(separator: ", ")).")
                }
                let decoded = try JSONDecoder().decode(AgentWorkflowPresetOptions.self, from: JSONEncoder().encode(rawOptions))
                presetOptions = decoded.isEmpty ? nil : decoded
            } else {
                guard topLevelOptionKeys.allSatisfy({ p[$0] == nil || p[$0] == .null || p[$0]?.boolValue != nil }) else {
                    throw AgentWorkflowError("Expected boolean preset option flags.")
                }
                let maximumRounds: Int?
                if let rawMaxRounds = p["maximumRounds"], rawMaxRounds != .null {
                    guard let value = rawMaxRounds.intValue else {
                        throw AgentWorkflowError("Expected an integer maximumRounds.")
                    }
                    maximumRounds = value
                } else {
                    maximumRounds = nil
                }
                let built = AgentWorkflowPresetOptions(
                    commit: p["commit"]?.boolValue,
                    acceptance: p["acceptance"]?.boolValue,
                    publish: p["publish"]?.boolValue,
                    requiresArtifacts: p["requiresArtifacts"]?.boolValue,
                    maximumRounds: maximumRounds
                )
                presetOptions = built.isEmpty ? nil : built
            }
            let startRoomID = try p["roomID"].flatMap { $0 == .null ? nil : try OrbieAPIParameters.uuid(p, "roomID") }
            let input = try p["initialInput"].map { try JSONDecoder().decode(AgentWorkflowInput.self, from: JSONEncoder().encode($0)) }
            let (bindings, expected) = try await resolveRoleBindings(p["roleBindings"], caller: caller.agentID, requestID: requestID, service: service)
            let launchSpecs = try resolveRoleLaunchSpecs(p["roleLaunchSpecs"])
            let parentID = try p["parentMessageID"].map { _ in try OrbieAPIParameters.uuid(p, "parentMessageID") }
            // Match an existing persisted start request BEFORE rejecting genuinely new launches.
            let preStartSnapshot = try await service.snapshot()
            let existing = try preStartSnapshot.existingStart(
                requestID, definitionID: id, revision: revision, initialInput: input,
                roleBindings: bindings, roleLaunchSpecs: launchSpecs, expectedInstances: expected,
                allowDirectoryMismatch: allowDirectoryMismatch,
                presetOptions: presetOptions,
                startRoomID: startRoomID
            )
            // Validate deterministic preset option contracts BEFORE reserving a delegation slot (#1b).
            let normalizedPresetOptions: AgentWorkflowPresetOptions?
            if let scenario = AgentWorkflowScenario.builtIn(id: id) {
                normalizedPresetOptions = try presetOptions?.normalizedOrNil(for: scenario)
            } else if let presetOptions, !presetOptions.isEmpty {
                throw AgentWorkflowError("Preset options are only supported for built-in workflow configurations.")
            } else {
                normalizedPresetOptions = nil
            }
            if
                existing == nil,
                let resolved = try? preStartSnapshot.resolvedStartDefinition(
                    id: id,
                    expectedRevision: revision,
                    presetOptions: normalizedPresetOptions,
                    startRoomID: startRoomID
                ) {
                let effective = try resolved.definition.applyingRoleOverrides(
                    bindings: bindings,
                    launchSpecs: launchSpecs,
                    allowsCrossHost: true
                )
                try validateStaticWorkflowLaunchDirectories(
                    effective,
                    checkExplicitTargetDirectory: false
                )
            }
            let link: OrbieDelegation?
            if let parentID {
                guard ["summarize", "notify"].allSatisfy({ p[$0] == nil || p[$0]?.boolValue != nil }) else { throw AgentWorkflowError("Expected boolean result preferences.") }
                let parent = try await interaction.store.message(parentID)
                if existing != nil, parent?.delegations?.contains(where: { $0.requestID == requestID && $0.workflowDefinitionID == id }) != true {
                    throw AgentWorkflowError("This run belongs to an earlier request. Inspect it instead of starting it again.")
                }
                let savedFingerprint = parent?.delegations?.first(where: { $0.requestID == requestID && $0.workflowDefinitionID == id })?.fingerprint
                let fingerprint = try Self.workflowStartFingerprint(
                    params: p,
                    scenario: AgentWorkflowScenario.builtIn(id: id),
                    rawPresetOptions: presetOptions,
                    normalizedPresetOptions: normalizedPresetOptions,
                    savedFingerprint: savedFingerprint
                )
                link = try await interaction.store.reserveWorkflow(parentID: parentID, caller: caller, request: .init(
                    requestID: requestID, messageID: UUID(), fingerprint: fingerprint,
                    notify: p["notify"]?.boolValue ?? false, summarize: p["summarize"]?.boolValue ?? true, workflowDefinitionID: id
                ), existingRun: existing != nil)
            } else {
                link = nil
            }
            do {
                run = try await service.start(
                    definitionID: id, expectedRevision: revision, requestID: requestID, authorizationExpiresAt: expires,
                    initialInput: input, roleBindings: bindings, roleLaunchSpecs: launchSpecs, expectedInstances: expected, retain: parentID != nil,
                    allowDirectoryMismatch: allowDirectoryMismatch,
                    forbiddenAutoCreateDirectory: orbieDirectoryPath,
                    presetOptions: normalizedPresetOptions,
                    startRoomID: startRoomID
                )
                if let parentID, let link {
                    try await interaction.store.changeLink(parentID: parentID, messageID: link.messageID) { $0.issue = nil }
                    try await interaction.store.reconcileWorkflowResults(service.snapshot())
                }
            } catch {
                if let parentID, let link {
                    let reason = OrbieAgentCatalog.bounded(error.localizedDescription, bytes: 1_024)
                    try await interaction.store.changeLink(parentID: parentID, messageID: link.messageID) { $0.issue = reason }
                    try await interaction.store.reconcileWorkflowResults(service.snapshot())
                }
                throw error
            }
        case "orbie.workflows.pause": run = try await service.pause(runID: id, expectedRevision: revision)
        case "orbie.workflows.resume":
            let expires = p["expiresAt"]?.stringValue.flatMap { ISO8601DateFormatter().date(from: $0) }
            guard p["expiresAt"] == nil || expires != nil else { throw AgentWorkflowError("Expected an ISO-8601 authorization expiry.") }
            run = try await service.resume(runID: id, expectedRevision: revision, authorizationExpiresAt: expires)
        case "orbie.workflows.end": run = try await service.end(runID: id, expectedRevision: revision)
        default: throw AgentWorkflowError("Unsupported Orbie management command.")
        }
        return try ["run": OrbieAPIParameters.encode(AgentWorkflowRunSummary(run))]
    }

    private func handleOrbieSchedule(_ request: JSONRPCRequest, caller: AgentWorkflowInstance) async throws -> [String: JSONValue] {
        guard let scheduleService = schedules() else {
            throw AgentScheduleError("Schedules are unavailable on this Host.", code: "unavailable")
        }
        let p = request.params
        let hostID = caller.hostID
        switch request.method {
        case "orbie.schedules.list":
            try AgentScheduleRPCCodec.assertAllowedKeys(p, allowed: [])
            let response = try await scheduleService.handle(.init(.list, expectedHostID: hostID), ownerScope: .orbieManaged)
            return try AgentScheduleRPCCodec.encodeResponse(response)
        case "orbie.schedules.show":
            try AgentScheduleRPCCodec.assertAllowedKeys(p, allowed: ["id"])
            let id = try AgentScheduleRPCCodec.requireUUID(p, "id")
            let response = try await scheduleService.handle(.init(.show(id: id), expectedHostID: hostID), ownerScope: .orbieManaged)
            return try AgentScheduleRPCCodec.encodeResponse(response)
        case "orbie.schedules.history":
            try AgentScheduleRPCCodec.assertAllowedKeys(p, allowed: ["id"])
            let id = try AgentScheduleRPCCodec.requireUUID(p, "id")
            let response = try await scheduleService.handle(.init(.history(id: id), expectedHostID: hostID), ownerScope: .orbieManaged)
            return try AgentScheduleRPCCodec.encodeResponse(response)
        case "orbie.schedules.create":
            let draft = try AgentScheduleRPCCodec.parseCreateDraft(p)
            let response = try await scheduleService.handle(.init(.create(draft: draft), expectedHostID: hostID), ownerScope: .orbieManaged)
            return try AgentScheduleRPCCodec.encodeResponse(response)
        case "orbie.schedules.update":
            try AgentScheduleRPCCodec.assertUpdateAllowedKeys(p)
            let id = try AgentScheduleRPCCodec.requireUUID(p, "id")
            let revision = try AgentScheduleRPCCodec.requireRevision(p)
            let currentResp = try await scheduleService.handle(.init(.show(id: id), expectedHostID: hostID), ownerScope: .orbieManaged)
            guard let existing = currentResp.schedule else {
                throw AgentScheduleError("Schedule was not found.", code: "not_found")
            }
            guard existing.revision == revision else {
                throw AgentScheduleError(
                    "Schedule changed on the Host (expected revision \(revision), current \(existing.revision)). Reload and try again.",
                    code: "revision_conflict"
                )
            }
            let draft = try AgentScheduleRPCCodec.parseUpdateDraft(p, merging: existing)
            let response = try await scheduleService.handle(
                .init(.update(id: id, expectedRevision: revision, draft: draft), expectedHostID: hostID),
                ownerScope: .orbieManaged
            )
            return try AgentScheduleRPCCodec.encodeResponse(response)
        case "orbie.schedules.enable":
            try AgentScheduleRPCCodec.assertAllowedKeys(p, allowed: ["id", "revision", "reconfirm"])
            let id = try AgentScheduleRPCCodec.requireUUID(p, "id")
            let revision = try AgentScheduleRPCCodec.requireRevision(p)
            let reconfirm = p["reconfirm"]?.boolValue ?? false
            if p["reconfirm"] != nil && p["reconfirm"]?.boolValue == nil {
                throw AgentScheduleError("Parameter 'reconfirm' must be a boolean.", code: "invalid_params")
            }
            let response = try await scheduleService.handle(
                .init(.setEnabled(id: id, expectedRevision: revision, enabled: true, reconfirm: reconfirm), expectedHostID: hostID),
                ownerScope: .orbieManaged
            )
            return try AgentScheduleRPCCodec.encodeResponse(response)
        case "orbie.schedules.disable":
            try AgentScheduleRPCCodec.assertAllowedKeys(p, allowed: ["id", "revision"])
            let id = try AgentScheduleRPCCodec.requireUUID(p, "id")
            let revision = try AgentScheduleRPCCodec.requireRevision(p)
            let response = try await scheduleService.handle(
                .init(.setEnabled(id: id, expectedRevision: revision, enabled: false, reconfirm: false), expectedHostID: hostID),
                ownerScope: .orbieManaged
            )
            return try AgentScheduleRPCCodec.encodeResponse(response)
        case "orbie.schedules.delete":
            try AgentScheduleRPCCodec.assertAllowedKeys(p, allowed: ["id", "revision"])
            let id = try AgentScheduleRPCCodec.requireUUID(p, "id")
            let revision = try AgentScheduleRPCCodec.requireRevision(p)
            let response = try await scheduleService.handle(
                .init(.delete(id: id, expectedRevision: revision), expectedHostID: hostID),
                ownerScope: .orbieManaged
            )
            return try AgentScheduleRPCCodec.encodeResponse(response)
        case "orbie.schedules.run_now":
            try AgentScheduleRPCCodec.assertAllowedKeys(p, allowed: ["id", "revision"])
            let id = try AgentScheduleRPCCodec.requireUUID(p, "id")
            let revision = try AgentScheduleRPCCodec.requireRevision(p)
            let response = try await scheduleService.handle(
                .init(.runNow(id: id, expectedRevision: revision), expectedHostID: hostID),
                ownerScope: .orbieManaged
            )
            return try AgentScheduleRPCCodec.encodeResponse(response)
        default:
            throw AgentScheduleError("Unsupported Orbie schedule command.", code: "method_not_found")
        }
    }

    private func resolveRoleBindings(
        _ value: JSONValue?, caller: AgentID, requestID: UUID, service: AgentWorkflowService
    ) async throws -> (targets: [UUID: AgentWorkflowTarget]?, expected: [UUID: AgentWorkflowInstance]?) {
        guard let value else { return (nil, nil) }
        guard case let .object(roles) = value, !roles.isEmpty else { throw AgentWorkflowError("Expected a nonempty role-to-target object.") }
        var targets: [UUID: AgentWorkflowTarget] = [:]
        var selections: [UUID: OrbieDiscoveredAgent] = [:]
        for (key, entry) in roles {
            guard let role = UUID(uuidString: key), targets[role] == nil else { throw AgentWorkflowError("Choose distinct role UUIDs.") }
            guard case let .object(fields) = entry else { throw AgentWorkflowError("Expected an Agent from discover or a Host target.") }
            let data = try JSONEncoder().encode(entry)
            if Set(fields.keys) == ["hostID", "windowID", "paneID"] {
                targets[role] = try JSONDecoder().decode(AgentWorkflowTarget.self, from: data)
            } else {
                let selection = try JSONDecoder().decode(OrbieDiscoveredAgent.self, from: data)
                guard selection.target.hostID == caller.hostID, selection.target.agentID != caller else {
                    throw AgentWorkflowError("Choose another Agent on this Host for each role.")
                }
                targets[role] = selection.target
                selections[role] = selection
            }
        }
        guard !selections.isEmpty else { return (targets, nil) }
        guard selections.count == targets.count else { throw AgentWorkflowError("Use complete discover entries for all roles together.") }
        // A replay must identify the original selection even after a first
        // conversation receipt, process replacement or terminal closure.
        let original = try await service.snapshot().startSelections?[requestID]
        let instances = try await interaction.catalog.snapshot()
        var expected: [UUID: AgentWorkflowInstance] = [:]
        for (role, selection) in selections {
            let candidate = original == nil ? instances.first { $0.id == selection.instanceID } : original?[role]
            guard let candidate, selection.matches(candidate) else {
                throw AgentWorkflowError("A selected Agent changed. Refresh agents discover before starting.")
            }
            expected[role] = candidate
        }
        return (targets, expected)
    }

    private func resolveRoleLaunchSpecs(_ value: JSONValue?) throws -> [UUID: AgentWorkflowAgentLaunchSpec]? {
        guard let value else { return nil }
        guard case let .object(roles) = value, !roles.isEmpty else {
            throw AgentWorkflowError("Expected a nonempty role-to-launch-spec object.")
        }
        var specs: [UUID: AgentWorkflowAgentLaunchSpec] = [:]
        for (key, entry) in roles {
            guard let role = UUID(uuidString: key), specs[role] == nil else {
                throw AgentWorkflowError("Choose distinct role UUIDs for roleLaunchSpecs.")
            }
            let data = try JSONEncoder().encode(entry)
            let spec = try JSONDecoder().decode(AgentWorkflowAgentLaunchSpec.self, from: data)
            if spec.destination == .newRoom, spec.workingDirectory == nil {
                try spec.validate(fallbackWorkingDirectory: "/workflow-target")
            } else {
                try spec.validate()
            }
            specs[role] = spec
        }
        return specs
    }

    /// Validates only statically determinable directories (explicit target, explicit
    /// spec directory, inherited target directory, or statically followed explicit
    /// directory). Dynamic `.existingRoom` and bound-Agent directories are decided
    /// authoritatively from live tmux state in `AgentWorkflowService.start` / `store.start`
    /// so stale cached pane state never falsely rejects a live-valid workflow.
    private func validateStaticWorkflowLaunchDirectories(
        _ definition: AgentWorkflowDefinition,
        checkExplicitTargetDirectory: Bool
    ) throws {
        if checkExplicitTargetDirectory, let targetDir = definition.normalizedWorkingDirectoryInput {
            try validateNonOrbieLaunchDirectory(targetDir)
        }
        guard let launchSpecs = definition.agentLaunchSpecs, !launchSpecs.isEmpty else { return }
        let roleNames = Dictionary(uniqueKeysWithValues: definition.agents.map { ($0.id, $0.name) })
        for (roleID, spec) in launchSpecs {
            let roleName = roleNames[roleID]
            if let explicit = spec.workingDirectory?.trimmingCharacters(in: .whitespacesAndNewlines), !explicit.isEmpty {
                try validateNonOrbieLaunchDirectory(explicit, roleName: roleName)
                continue
            }
            if let inherited = definition.normalizedWorkingDirectoryInput {
                try validateNonOrbieLaunchDirectory(inherited, roleName: roleName)
                continue
            }
            if spec.destination == .followBoundRole {
                switch definition.followDestinationSource(for: roleID, in: []) {
                case let .explicitDirectory(dir):
                    try validateNonOrbieLaunchDirectory(dir, roleName: roleName)
                case let .existingRoom(_, explicitDir?):
                    try validateNonOrbieLaunchDirectory(explicitDir, roleName: roleName)
                case .boundInstance,
                     .existingRoom(_, nil),
                     nil:
                    break
                }
            }
        }
    }

    private static func workflowStartFingerprint(
        params: [String: JSONValue],
        scenario: AgentWorkflowScenario?,
        rawPresetOptions: AgentWorkflowPresetOptions?,
        normalizedPresetOptions: AgentWorkflowPresetOptions?,
        savedFingerprint: Data?
    ) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        func hash(_ dict: [String: JSONValue]) throws -> Data {
            Data(SHA256.hash(data: try encoder.encode(dict)))
        }
        guard let scenario else {
            return try hash(params)
        }

        // Canonicalize all built-in preset option shapes (top-level flags, empty presetOptions,
        // explicit default maximumRounds, and nested presetOptions) into one representation.
        var base = params
        for key in ["commit", "acceptance", "publish", "requiresArtifacts", "maximumRounds", "presetOptions"] {
            base.removeValue(forKey: key)
        }
        var canonical = base
        if let normalizedPresetOptions {
            canonical["presetOptions"] = try OrbieAPIParameters.encode(normalizedPresetOptions)
        }
        let canonicalHash = try hash(canonical)
        guard let savedFingerprint, savedFingerprint != canonicalHash else {
            return canonicalHash
        }

        // Preserve backward compatibility with pre-change persisted delegations (which hashed
        // raw parameters before preset canonicalization and could never carry custom maximumRounds).
        if
            normalizedPresetOptions?.maximumRounds == nil,
            try matchesLegacyWorkflowStartFingerprint(
                params: params,
                base: base,
                scenario: scenario,
                rawPresetOptions: rawPresetOptions,
                normalizedPresetOptions: normalizedPresetOptions,
                savedFingerprint: savedFingerprint,
                hash: hash
            ) {
            return savedFingerprint
        }
        return canonicalHash
    }

    private static func matchesLegacyWorkflowStartFingerprint(
        params: [String: JSONValue],
        base: [String: JSONValue],
        scenario: AgentWorkflowScenario,
        rawPresetOptions: AgentWorkflowPresetOptions?,
        normalizedPresetOptions: AgentWorkflowPresetOptions?,
        savedFingerprint: Data,
        hash: ([String: JSONValue]) throws -> Data
    ) throws -> Bool {
        let defaultMax = scenario.defaultMaximumRounds(publish: rawPresetOptions?.publish == true)
        var strippedRaw = params
        if let rawTop = strippedRaw["maximumRounds"], rawTop == .null || (defaultMax != nil && rawTop.intValue == defaultMax) {
            strippedRaw.removeValue(forKey: "maximumRounds")
        }
        if case var .object(optionsObj) = strippedRaw["presetOptions"], let rawNested = optionsObj["maximumRounds"] {
            if rawNested == .null || (defaultMax != nil && rawNested.intValue == defaultMax) {
                optionsObj.removeValue(forKey: "maximumRounds")
                if optionsObj.isEmpty {
                    strippedRaw.removeValue(forKey: "presetOptions")
                } else {
                    strippedRaw["presetOptions"] = .object(optionsObj)
                }
            }
        }
        if try hash(strippedRaw) == savedFingerprint {
            return true
        }
        for optionMap in legacyPresetOptionMaps(for: scenario, normalized: normalizedPresetOptions) {
            if !optionMap.isEmpty {
                var legacyTop = base
                for (key, value) in optionMap {
                    legacyTop[key] = value
                }
                if try hash(legacyTop) == savedFingerprint {
                    return true
                }
            }
            var legacyNested = base
            legacyNested["presetOptions"] = .object(optionMap)
            if try hash(legacyNested) == savedFingerprint {
                return true
            }
        }
        return false
    }

    /// Enumerates every valid pre-change (non-null) boolean preset option map that normalizes
    /// to `normalized` for `scenario` (excluding custom `maximumRounds`), so historical raw-param
    /// delegations remain compatible across top-level and nested `presetOptions` retries.
    private static func legacyPresetOptionMaps(
        for scenario: AgentWorkflowScenario,
        normalized: AgentWorkflowPresetOptions?
    ) -> [[String: JSONValue]] {
        if let normalized {
            if scenario.group == .development, normalized.commit == true, normalized.acceptance == nil {
                return [["commit": .bool(true)]]
            }
            if scenario == .release, normalized.publish == true {
                if normalized.requiresArtifacts == false {
                    return [["publish": .bool(true), "requiresArtifacts": .bool(false)]]
                }
                return [
                    ["publish": .bool(true)],
                    ["publish": .bool(true), "requiresArtifacts": .bool(true)],
                ]
            }
            return []
        }
        switch scenario.group {
        case .development:
            return [[:], ["commit": .bool(false)]]
        case .delivery:
            return [[:], ["publish": .bool(false)]]
        case .analysis:
            return [[:]]
        }
    }
}
