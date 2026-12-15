import CtrlxCommon
import CtrlxNetworking
import Foundation

/// Shared UI services remain the only writers and execution authorities.
@MainActor
final class OrbieManagementService {
    var dispatching: Set<UUID> = []
    let orbiters: OrbiterService
    let interaction: AgentMessageService
    private let workflows: () -> AgentWorkflowService?
    private let engines: () throws -> JSONValue
    private let open: (String) async throws -> Void
    private let vocabulary: PersonalVocabularyClient

    init(
        orbiters: OrbiterService,
        interaction: AgentMessageService,
        workflows: @escaping () -> AgentWorkflowService?,
        vocabulary: PersonalVocabularyClient = .liveValue,
        engines: @escaping () throws -> JSONValue = { .array([]) },
        open: @escaping (String) async throws -> Void = { _ in throw AgentWorkflowError("Open is unavailable.") }
    ) {
        self.orbiters = orbiters
        self.interaction = interaction
        self.workflows = workflows
        self.vocabulary = vocabulary
        self.engines = engines
        self.open = open
    }

    func handle(_ request: JSONRPCRequest, caller: AgentWorkflowInstance) async throws -> [String: JSONValue] {
        let p = request.params
        switch request.method {
        case "orbie.agents.delegate": return try await delegate(p, caller: caller)
        case "orbie.vocabulary.preset":
            try OrbieAPIParameters.only(p, [])
            return try ["id": .string(VocabularyOrbiterTask.presetID), "version": .int(1), "title": .string(VocabularyOrbiterTask.title), "instructions": .string(VocabularyOrbiterTask.instructions), "inputExample": OrbieAPIParameters.encode(VocabularyOrbiterInput(sourceID: "explicit-selection-id", terms: ["Orbie", "欧比"], aliases: ["欧比": "Orbie"])), "outputs": .array([.string("COLLECTION.json"), .string("RESULT.md")])]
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
                try await orbiters.send(id, text: VocabularyOrbiterTask.prompt, messageID: task.messageID, expected: expected)
            }
            let saved = try await interaction.store.message(task.messageID)
            let issue = saved == nil ? orbiters.availability(record) : saved?.issue
            return try ["id": .string(id), "presetID": .string(VocabularyOrbiterTask.presetID), "messageID": .string(task.messageID.uuidString), "message": saved.map { try OrbieAPIParameters.encode(OrbieMessageSummary($0)) } ?? .null, "issue": issue.map(JSONValue.string) ?? .null]
        case "orbie.vocabulary.applyResult":
            try OrbieAPIParameters.only(p, ["id", "messageID"])
            let proposal = try await orbiters.vocabularyResult(OrbieAPIParameters.string(p, "id"), messageID: OrbieAPIParameters.uuid(p, "messageID"))
            return try ["vocabulary": OrbieAPIParameters.encode(await vocabulary.apply(proposal))]
        case "orbie.vocabulary.show":
            try OrbieAPIParameters.only(p, [])
            return try ["vocabulary": OrbieAPIParameters.encode(await vocabulary.read())]
        case "orbie.vocabulary.apply":
            try OrbieAPIParameters.only(p, ["collection"])
            guard let value = p["collection"] else { throw VocabularyError("Expected a collection.") }
            let data = try JSONEncoder().encode(value)
            guard data.count <= 32_000 else { throw VocabularyError("Collect at most 32 KB at a time.") }
            let collection = try JSONDecoder().decode(VocabularyCollection.self, from: data)
            return try ["vocabulary": OrbieAPIParameters.encode(await vocabulary.apply(collection))]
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
            try OrbieAPIParameters.only(p, [])
            return try ["engines": engines(), "hostID": .string(caller.hostID.uuidString)]
        case "orbie.agents.create":
            try OrbieAPIParameters.only(p, ["requestID", "title", "directory", "goal", "pluginID", "providerID"])
            guard p["providerID"] == nil || p["providerID"]?.stringValue != nil else { throw AgentWorkflowError("Expected a Provider ID string.") }
            let draft = try OrbiterDraft(id: OrbieAPIParameters.uuid(p, "requestID"), title: OrbieAPIParameters.string(p, "title"), goal: OrbieAPIParameters.string(p, "goal"), directory: OrbieAPIParameters.string(p, "directory"))
            let id = try await orbiters.create(pluginID: OrbieAPIParameters.string(p, "pluginID"), providerID: p["providerID"]?.stringValue, configuration: draft, reuseCreation: true)
            return ["id": .string(id), "requestID": .string(draft.id.uuidString), "sent": .bool(false)]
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
                try await orbiters.stopWaiting(message)
                return ["messageID": .string(id.uuidString), "nativeAgentStopped": .bool(false)]
            default:
                let id = try OrbieAPIParameters.uuid(p, "messageID")
                let text = try OrbieAPIParameters.string(p, "text")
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
                try await orbiters.send(record.id, text: text, messageID: id, expected: instance)
                let saved = try await interaction.store.message(id)
                return try ["messageID": .string(id.uuidString), "message": saved.map { try OrbieAPIParameters.encode(OrbieMessageSummary($0)) } ?? .null]
            }
        default:
            return try await controlWorkflow(request, caller: caller)
        }
    }

    func expected(_ p: [String: JSONValue], _ instance: AgentWorkflowInstance, allowsEmptyConversation: Bool = false) throws {
        guard
            let conversation = p["conversationID"]?.stringValue,
            conversation == instance.conversationID && (!conversation.isEmpty || allowsEmptyConversation) || (allowsEmptyConversation && conversation.isEmpty),
            try OrbieAPIParameters.string(p, "runtimeID") == instance.processRuntimeID else { throw AgentWorkflowError("The Agent process or conversation changed. Refresh before sending or associating.") }
    }

    private func controlWorkflow(_ request: JSONRPCRequest, caller: AgentWorkflowInstance) async throws -> [String: JSONValue] {
        guard let service = workflows() else { throw AgentWorkflowError("Workflows are unavailable.") }
        let p = request.params
        if request.method == "orbie.workflows.validate" || request.method == "orbie.workflows.save" {
            try OrbieAPIParameters.only(p, ["definition", "revision"])
            guard let value = p["definition"] else { throw AgentWorkflowError("Expected a workflow definition.") }
            let definition = try JSONDecoder().decode(AgentWorkflowDefinition.self, from: JSONEncoder().encode(value))
            guard definition.hostID == caller.hostID else { throw AgentWorkflowError("The definition belongs to another Host.") }
            try AgentWorkflowWire.validate(definition)
            if request.method == "orbie.workflows.validate" {
                return try ["valid": .bool(true), "definition": OrbieAPIParameters.encode(AgentWorkflowDefinitionSummary(definition))]
            }
            guard p["revision"] == nil || p["revision"]?.intValue != nil else { throw AgentWorkflowError("Expected an integer revision.") }
            let saved = try await service.save(definition, expectedRevision: p["revision"]?.intValue)
            return try ["definition": OrbieAPIParameters.encode(AgentWorkflowDefinitionSummary(saved))]
        }
        try OrbieAPIParameters.only(p, request.method == "orbie.workflows.start" ? ["id", "revision", "requestID", "expiresAt", "initialInput", "roleBindings"] : ["id", "revision", "requestID", "expiresAt"])
        let id = try OrbieAPIParameters.uuid(p, "id")
        guard let revision = p["revision"]?.intValue, revision >= 1 else { throw AgentWorkflowError("Use the latest revision from workflows show or run.") }
        let run: AgentWorkflowRun
        switch request.method {
        case "orbie.workflows.start":
            let requestID = try OrbieAPIParameters.uuid(p, "requestID")
            guard let expires = p["expiresAt"]?.stringValue.flatMap({ ISO8601DateFormatter().date(from: $0) }) else { throw AgentWorkflowError("Provide an explicit ISO-8601 authorization expiry.") }
            let input = try p["initialInput"].map { try JSONDecoder().decode(AgentWorkflowInput.self, from: JSONEncoder().encode($0)) }
            var bindings: [UUID: AgentWorkflowTarget]?
            if let value = p["roleBindings"] {
                guard case let .object(roles) = value, !roles.isEmpty else { throw AgentWorkflowError("Expected a nonempty role-to-target object.") }
                var parsed: [UUID: AgentWorkflowTarget] = [:]
                for (key, value) in roles {
                    guard let roleID = UUID(uuidString: key), parsed[roleID] == nil else { throw AgentWorkflowError("Choose distinct role UUIDs.") }
                    parsed[roleID] = try JSONDecoder().decode(AgentWorkflowTarget.self, from: JSONEncoder().encode(value))
                }
                bindings = parsed
            }
            run = try await service.start(definitionID: id, expectedRevision: revision, requestID: requestID, authorizationExpiresAt: expires, initialInput: input, roleBindings: bindings)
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
}
