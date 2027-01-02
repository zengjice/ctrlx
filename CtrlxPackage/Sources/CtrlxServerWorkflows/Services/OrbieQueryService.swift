import CtrlxServerCore
import CtrlxNetworking
import CtrlxPluginProtocol
import Foundation

/// OS peer ancestry and the current native conversation authorize every operation.
package actor OrbieQueryService {
    package static let methods = [
        "orbie.tabs.list", "orbie.tabs.content", "orbie.agents.delegate", "orbie.agents.pending",
        "orbie.agents.list", "orbie.agents.show", "orbie.agents.discover", "orbie.agents.history", "orbie.agents.receipt",
        "orbie.agents.create", "orbie.agents.fork", "orbie.agents.associate", "orbie.agents.send", "orbie.agents.restore", "orbie.agents.stopWaiting", "orbie.agents.open",
        "orbie.workflows.list", "orbie.workflows.show", "orbie.workflows.runs", "orbie.workflows.run",
        "orbie.workflows.invocations", "orbie.workflows.text", "orbie.workflows.backgroundResult",
        "orbie.workflows.start", "orbie.workflows.pause", "orbie.workflows.resume", "orbie.workflows.end",
        "orbie.workflows.save", "orbie.workflows.validate", "orbie.engines",
        "orbie.schedules.list", "orbie.schedules.show", "orbie.schedules.history",
        "orbie.schedules.create", "orbie.schedules.update", "orbie.schedules.enable",
        "orbie.schedules.disable", "orbie.schedules.delete", "orbie.schedules.run_now",
        "orbie.vocabulary.show", "orbie.vocabulary.snapshot",
        "orbie.vocabulary.preset", "orbie.vocabulary.collect", "orbie.vocabulary.applyResult",
    ]
    private let orbie: OrbieStore
    private let orbiters: OrbiterStore
    private let interaction: AgentMessageService
    private let workflows: @Sendable () async throws -> AgentWorkflowArchive?
    private let tabPanes: @Sendable () async -> [String: PaneState]
    private let tabModels: @Sendable () async -> [String: OrbieCachedTabModel]
    private let tabHistory: @Sendable (AgentWorkflowInstance, UUID?) async throws -> ChatIndexPage
    private let inspect: @Sendable (AgentWorkflowInstance) async throws -> AgentWorkflowInstance
    private let manage: @Sendable (JSONRPCRequest, AgentWorkflowInstance) async throws -> [String: JSONValue]

    package init(
        orbie: OrbieStore, orbiters: OrbiterStore, interaction: AgentMessageService,
        workflows: @escaping @Sendable () async throws -> AgentWorkflowArchive?,
        inspect: @escaping @Sendable (AgentWorkflowInstance) async throws -> AgentWorkflowInstance,
        tabPanes: @escaping @Sendable () async -> [String: PaneState] = { [:] },
        tabModels: @escaping @Sendable () async -> [String: OrbieCachedTabModel] = { [:] },
        tabHistory: @escaping @Sendable (AgentWorkflowInstance, UUID?) async throws -> ChatIndexPage = { _, _ in
            throw AgentWorkflowError("Native Agent history is unavailable.")
        },
        manage: @escaping @Sendable (JSONRPCRequest, AgentWorkflowInstance) async throws -> [String: JSONValue] = { _, _ in
            throw AgentWorkflowError("Orbie management is unavailable on this Host.")
        }
    ) {
        self.orbie = orbie
        self.orbiters = orbiters
        self.interaction = interaction
        self.workflows = workflows
        self.inspect = inspect
        self.tabPanes = tabPanes
        self.tabModels = tabModels
        self.tabHistory = tabHistory
        self.manage = manage
    }

    /// Returns `true` when `peer` belongs to the verified main Orbie AND an
    /// automatic Orbie review is currently blocking write operations (D4 / TC31).
    package func isAutomaticReviewActive(for peer: PluginIngressPeer) async throws -> Bool {
        let record = try await orbie.load()
        guard record.enabled, record.target != nil else { return false }
        let instances = try await interaction.catalog.snapshot(refresh: true)
        guard
            let current = record.currentInstance(in: instances),
            peer.contains(processID: current.processID, runtimeID: current.processRuntimeID) else {
            return false
        }
        let verified = try await inspect(current)
        guard current.matchesBinding(verified), UUID(uuidString: verified.conversationID) != nil else {
            return false
        }
        for id in record.messageIDs.reversed() {
            guard let item = try await interaction.store.message(id) else { continue }
            guard item.instance.matchesBinding(verified) else { break }
            if try await interaction.reviewBlocksWrites(item) {
                return true
            }
            if item.nativeEvent != nil {
                break
            }
        }
        return false
    }

    package func handle(_ request: JSONRPCRequest, peer: PluginIngressPeer?) async -> JSONRPCResponse {
        guard Self.methods.contains(request.method) else { return .methodNotFound(id: request.id, request.method) }
        guard let peer else { return denied(request.id) }
        do {
            let record = try await orbie.load()
            guard record.enabled, record.target != nil else { return denied(request.id) }
            let instances = try await interaction.catalog.snapshot(refresh: true)
            guard
                let current = record.currentInstance(in: instances),
                peer.contains(processID: current.processID, runtimeID: current.processRuntimeID) else { return denied(request.id) }
            let verified = try await inspect(current)
            guard current.matchesBinding(verified), UUID(uuidString: verified.conversationID) != nil else { return denied(request.id) }
            if request.method == "orbie.agents.delegate" {
                let parent = try OrbieAPIParameters.uuid(request.params, "parentMessageID")
                guard record.messageIDs.last == parent else { throw AgentWorkflowError("Use the current Orbie message ID.") }
                _ = try await interaction.store.checkParent(parent, caller: verified)
            }
            let index = try await orbiters.load()
            guard index.hostID == record.hostID else { return denied(request.id) }
            let result = try await read(request, record: record, index: index, instances: instances, caller: verified)
            return .init(id: request.id, result: result)
        } catch let error as AgentScheduleError {
            return .init(id: request.id, error: .init(code: error.code, message: error.message))
        } catch {
            return .init(id: request.id, error: .init(code: "orbie_operation_failed", message: error.localizedDescription))
        }
    }

    private func read(_ request: JSONRPCRequest, record: OrbieRecord, index: OrbiterIndex, instances: [AgentWorkflowInstance], caller: AgentWorkflowInstance) async throws -> [String: JSONValue] {
        let p = request.params
        let method = request.method
        if method == "orbie.tabs.list" {
            let tabs = try OrbieTabs.list(p, caller: caller, instances: instances, panes: await tabPanes(), models: await tabModels(), index: index)
            return try page(tabs.map(OrbieAPIParameters.encode), key: "tabs", offset: p["offset"]?.intValue ?? 0, limit: p["limit"]?.intValue ?? 12)
        }
        if method == "orbie.tabs.content" {
            return try await OrbieTabs.content(p, caller: caller, instances: instances, inspect: inspect, history: tabHistory)
        }
        if method == "orbie.agents.pending" {
            try OrbieAPIParameters.only(p, ["limit", "offset"])
            guard
                p["limit"] == nil || (1...12).contains(p["limit"]?.intValue ?? -1),
                p["offset"] == nil || (0...100_000).contains(p["offset"]?.intValue ?? -1) else {
                throw AgentWorkflowError("Use limit 1–12 and a nonnegative offset.")
            }
            let pending = try await interaction.store.pendingDelegations(in: record.messageIDs)
            let waiting = instances.filter { $0.readiness == .awaitingHuman }
            return page(pending.map { parent, report in
                .object([
                    "parentMessageID": .string(parent.uuidString), "messageID": .string(report.messageID.uuidString),
                    "id": report.destination.map(JSONValue.string) ?? .null,
                    "summary": .string(report.displayText(waitingForUser: waiting)),
                ])
            }, key: "delegations", offset: p["offset"]?.intValue ?? 0, limit: p["limit"]?.intValue ?? 8)
        }
        if method == "orbie.agents.list" || method == "orbie.agents.discover" || method == "orbie.workflows.list" || method == "orbie.workflows.runs" {
            var allowed: Set = ["query", "limit", "offset"]
            if method != "orbie.agents.discover" {
                allowed.insert("since")
            }
            if method == "orbie.workflows.list" {
                allowed.insert("tag")
            }
            if method == "orbie.workflows.runs" {
                allowed.insert("id")
                allowed.insert("roomID")
            }
            try OrbieAPIParameters.only(p, allowed)
            let query = p["query"]?.stringValue ?? ""
            let limit = p["limit"]?.intValue ?? 8
            let offset = p["offset"]?.intValue ?? 0
            let since = p["since"]?.stringValue.flatMap { ISO8601DateFormatter().date(from: $0) }
            let tag = p["tag"]?.stringValue
            guard
                query.utf8.count <= 256, (1...12).contains(limit), (0...100_000).contains(offset),
                p["query"] == nil || p["query"]?.stringValue != nil,
                p["limit"] == nil || p["limit"]?.intValue != nil,
                p["offset"] == nil || p["offset"]?.intValue != nil,
                p["since"] == nil || since != nil,
                p["tag"] == nil || tag.map({ $0.utf8.count <= 32 }) == true else { throw AgentWorkflowError("Use limit 1–12, a nonnegative offset and an ISO-8601 since date.") }
            if method == "orbie.agents.discover" {
                let inactive = Set(index.agents.filter { $0.bot != nil && $0.bot?.effectiveState != .active }.compactMap(\.agentID))
                let panes = await tabPanes()
                func matchedPane(for instance: AgentWorkflowInstance) -> PaneState? {
                    guard let pane = panes[instance.paneID], instance.workspacePane.isSamePane(as: pane.workspaceIdentity) else {
                        return nil
                    }
                    return pane
                }
                let found = instances.filter { instance in
                    guard instance.agentID != caller.agentID, !inactive.contains(instance.agentID) else { return false }
                    guard !query.isEmpty else { return true }
                    let pane = matchedPane(for: instance)
                    let searchable = [instance.displayName, instance.workingDirectory, pane?.sessionName, pane?.customDescription]
                        .compactMap { $0 }
                        .joined(separator: " ")
                    return searchable.localizedStandardContains(query)
                }.sorted { $0.agentID.paneID.uuidString < $1.agentID.paneID.uuidString }
                let cachedModels = await tabModels()
                var results: [JSONValue] = []
                for instance in found.dropFirst(offset).prefix(limit) {
                    let pane = matchedPane(for: instance)
                    let directoryMatches = pane.map { OrbieTabs.matchesDirectory($0.currentPath, instance.workingDirectory) } ?? false
                    var candidate = OrbieDiscoveredAgent(
                        instance: instance,
                        associated: index.agents.contains { $0.agentID == instance.agentID },
                        modelSelection: cachedModels[instance.paneID]?.matching(instance),
                        room: pane?.sessionName,
                        customDescription: pane?.customDescription,
                        inOrbieRoom: pane.map { $0.orbieHostID == caller.hostID },
                        gitWorktreePath: directoryMatches ? pane?.gitWorktreePath : nil,
                        gitBranch: directoryMatches ? pane?.gitBranch : nil
                    )
                    candidate.availability = try await interaction.availability(instance.agentID)
                    try results.append(OrbieAPIParameters.encode(candidate))
                }
                return pageResults(results, key: "agents", offset: offset, total: found.count)
            }
            if method == "orbie.agents.list" {
                var summaries: [OrbieAgentSummary] = []
                for agent in index.agents where agent.vocabularyBotID == nil && (agent.bot == nil || agent.bot?.effectiveState == .active || agent.bot?.effectiveState == .disabled) {
                    summaries += try await summary(agent, instances: instances)
                }
                let found = summaries.filter {
                    $0.updatedAt >= (since ?? .distantPast) && (query.isEmpty || "\($0.title) \($0.project) \($0.duties ?? "")".localizedStandardContains(query))
                }.sorted { $0.updatedAt > $1.updatedAt }
                return try page(found.map(OrbieAPIParameters.encode), key: "agents", offset: offset, limit: limit)
            }
            guard let archive = try await workflows(), archive.hostID == caller.hostID else { throw AgentWorkflowError("Workflows are unavailable.") }
            if method == "orbie.workflows.runs" {
                let definitionID = try p["id"].map { _ in try OrbieAPIParameters.uuid(p, "id") }
                let roomID = try p["roomID"].map { _ in try OrbieAPIParameters.uuid(p, "roomID") }
                let found = archive.runs.filter { run in
                    let matchesDate = since.map { run.createdAt >= $0 } ?? true
                    let matchesRoom = roomID == nil || run.effectiveRoomID == roomID
                    return (definitionID == nil || run.definition.id == definitionID) && matchesRoom && (query.isEmpty || run.definition.name.localizedStandardContains(query)) && matchesDate
                }.sorted { $0.createdAt > $1.createdAt }
                return try page(found.map { run in
                    try OrbieAPIParameters.encode(AgentWorkflowRunSummary(
                        run,
                        includingAgents: false,
                        backgroundWaitingInvocationIDs: archive.backgroundWaitingInvocationIDs(in: run)
                    ))
                }, key: "runs", offset: offset, limit: limit)
            }
            func matchesWorkflowFilters(_ definition: AgentWorkflowDefinition) -> Bool {
                let matchesTag = tag.map { label in definition.tags?.contains { $0.caseInsensitiveCompare(label) == .orderedSame } == true } ?? true
                let matchesDate = since.map { date in archive.runs.contains { $0.definition.id == definition.id && $0.createdAt >= date } } ?? true
                let matchesQuery = query.isEmpty
                    || definition.name.localizedStandardContains(query)
                    || (definition.template?.scenarioID.localizedStandardContains(query) == true)
                return matchesQuery && matchesTag && matchesDate
            }
            // User-saved configurations appear before built-in presets so pagination never starves saved configs (D5).
            let userFound = archive.definitions
                .filter(matchesWorkflowFilters)
                .sorted { $0.id.uuidString < $1.id.uuidString }
            let builtInFound = AgentWorkflowScenario.builtInDefinitions(hostID: archive.hostID)
                .filter(matchesWorkflowFilters)
            let found = userFound + builtInFound
            return try page(found.map { try OrbieAPIParameters.encode(AgentWorkflowDefinitionSummary($0)) }, key: "workflows", offset: offset, limit: limit)
        }
        if method == "orbie.agents.show" || method == "orbie.agents.history" || method == "orbie.agents.receipt" {
            let allowed: Set<String> = method == "orbie.agents.show" ? ["id"] : method == "orbie.agents.receipt" ? ["id", "messageID"] : ["id", "endingAt", "limit"]
            try OrbieAPIParameters.only(p, allowed)
            let id = try OrbieAPIParameters.string(p, "id")
            let associated = index.agents.first { $0.id == id || $0.previousChatIDs?.contains(id) == true }
            if method == "orbie.agents.receipt" {
                let messageID = try OrbieAPIParameters.uuid(p, "messageID")
                let message: AgentMessage?
                if associated?.messageIDs.contains(messageID) == true {
                    message = try await interaction.store.message(messageID)
                } else {
                    message = try await interaction.store.delegatedMessage(messageID, target: id, parents: record.messageIDs)
                }
                return try ["message": message.map { try OrbieAPIParameters.encode(OrbieMessageSummary($0)) } ?? .null]
            }
            guard let agent = associated else { throw AgentWorkflowError("Choose an associated Agent from orbie agents list.") }
            if method == "orbie.agents.show" {
                return try ["agent": OrbieAPIParameters.encode(await summary(agent, instances: instances)[0])]
            }
            let limit = p["limit"]?.intValue ?? 8
            guard (1...12).contains(limit), p["limit"] == nil || p["limit"]?.intValue != nil else { throw AgentWorkflowError("Use limit 1–12.") }
            let end = try p["endingAt"].map { _ in try OrbieAPIParameters.uuid(p, "endingAt") }
            let history = try await interaction.store.page(agent.messageIDs, endingAt: end, limit: limit)
            return try ["messages": .array(history.messages.map { try OrbieAPIParameters.encode(OrbieMessageSummary($0)) }), "olderPageEndID": history.olderPageEndID.map { .string($0.uuidString) } ?? .null]
        }
        if method == "orbie.workflows.show" || method == "orbie.workflows.run" {
            try OrbieAPIParameters.only(
                p,
                method == "orbie.workflows.show"
                    ? ["id", "presetOptions", "commit", "acceptance", "publish", "requiresArtifacts"]
                    : ["id"]
            )
            let id = try OrbieAPIParameters.uuid(p, "id")
            guard let archive = try await workflows(), archive.hostID == caller.hostID else { throw AgentWorkflowError("Workflows are unavailable.") }
            if method == "orbie.workflows.show", var definition = archive.definition(id: id) {
                let presetOptions: AgentWorkflowPresetOptions?
                let topLevelOptionKeys = ["commit", "acceptance", "publish", "requiresArtifacts"]
                let hasTopLevelOptions = topLevelOptionKeys.contains { p[$0] != nil && p[$0] != .null }
                if let rawOptions = p["presetOptions"], rawOptions != .null {
                    if hasTopLevelOptions {
                        throw AgentWorkflowError("Pass either presetOptions or top-level preset option flags (commit, acceptance, publish, requiresArtifacts), not both.")
                    }
                    let decoded = try JSONDecoder().decode(AgentWorkflowPresetOptions.self, from: JSONEncoder().encode(rawOptions))
                    presetOptions = decoded.isEmpty ? nil : decoded
                } else {
                    guard topLevelOptionKeys.allSatisfy({ p[$0] == nil || p[$0] == .null || p[$0]?.boolValue != nil }) else {
                        throw AgentWorkflowError("Expected boolean preset option flags.")
                    }
                    let built = AgentWorkflowPresetOptions(
                        commit: p["commit"]?.boolValue,
                        acceptance: p["acceptance"]?.boolValue,
                        publish: p["publish"]?.boolValue,
                        requiresArtifacts: p["requiresArtifacts"]?.boolValue
                    )
                    presetOptions = built.isEmpty ? nil : built
                }
                if let presetOptions {
                    guard definition.isReadOnlyBuiltIn, let scenario = definition.builtInScenario else {
                        throw AgentWorkflowError("Preset options are only supported for built-in workflow presets.")
                    }
                    definition = try scenario.builtInDefinition(hostID: archive.hostID, options: presetOptions)
                }
                return try ["definition": OrbieAPIParameters.encode(definition)]
            }
            if method == "orbie.workflows.run", let run = archive.runs.first(where: { $0.id == id }) {
                let nodesByID = Dictionary(uniqueKeysWithValues: run.definition.nodes.map { ($0.id, $0) })
                let rolesByID = Dictionary(uniqueKeysWithValues: run.definition.agents.map { ($0.id, $0.name) })
                return try [
                    "run": OrbieAPIParameters.encode(AgentWorkflowRunState(
                        run,
                        currentInstances: run.isCrossHost ? archive.allInstances : archive.instances,
                        backgroundWaitingInvocationIDs: archive.backgroundWaitingInvocationIDs(in: run)
                    )),
                    "results": .array(run.reportedInvocations.compactMap { invocation in
                        guard invocation.approval == nil, let result = invocation.result else { return nil }
                        let node = nodesByID[invocation.nodeID]
                        let role = node?.agentInstanceID.flatMap { rolesByID[$0] }
                        return .object([
                            "invocationID": .string(invocation.id.uuidString),
                            "nodeID": .string(invocation.nodeID.uuidString),
                            "nodeName": .string(node?.name ?? "Step"),
                            "roleName": role.map(JSONValue.string) ?? .null,
                            "round": .int(invocation.round),
                            "text": .string(OrbieAgentCatalog.replyExcerpt(result.text)),
                            "truncated": .bool(result.text.utf8.count > 6_000),
                        ])
                    }),
                ]
            }
            throw AgentWorkflowError("Workflow or run not found on this Host.")
        }
        if method == "orbie.workflows.invocations" {
            try OrbieAPIParameters.only(p, ["runID", "offset", "limit"])
            let runID = try OrbieAPIParameters.uuid(p, "runID")
            let offset = p["offset"]?.intValue ?? 0
            let limit = p["limit"]?.intValue ?? 12
            guard (1...24).contains(limit), (0...100_000).contains(offset) else {
                throw AgentWorkflowError("Use limit 1–24 and a nonnegative offset.")
            }
            guard
                let archive = try await workflows(), archive.hostID == caller.hostID,
                let run = archive.runs.first(where: { $0.id == runID }) else {
                throw AgentWorkflowError("Workflow run not found on this Host.")
            }
            let backgroundWaiting = archive.backgroundWaitingInvocationIDs(in: run)
            let summaries = try run.invocations.map {
                try OrbieAPIParameters.encode(AgentWorkflowInvocationSummary($0, waitingForBackgroundWork: backgroundWaiting.contains($0.id)))
            }
            return page(summaries, key: "invocations", offset: offset, limit: limit)
        }
        if method == "orbie.workflows.text" {
            try OrbieAPIParameters.only(p, ["runID", "invocationID", "part", "offset"])
            let runID = try OrbieAPIParameters.uuid(p, "runID")
            let invocationID = try OrbieAPIParameters.uuid(p, "invocationID")
            let partRaw = p["part"]?.stringValue ?? "result"
            guard let part = ManageAgentWorkflows.TextPart(rawValue: partRaw) else {
                throw AgentWorkflowError("part must be 'input' or 'result'.")
            }
            let offset = p["offset"]?.intValue ?? 0
            guard
                let archive = try await workflows(), archive.hostID == caller.hostID,
                let run = archive.runs.first(where: { $0.id == runID }),
                let invocation = run.invocations.first(where: { $0.id == invocationID }) else {
                throw AgentWorkflowError("Workflow invocation not found on this Host.")
            }
            let fullText: String
            switch part {
            case .input: fullText = invocation.delivery.input.text
            case .result:
                guard let result = invocation.result else {
                    throw AgentWorkflowError("The Agent has not produced a verified result yet.")
                }
                fullText = result.text
            }
            let bytes = Array(fullText.utf8)
            guard (0...bytes.count).contains(offset), offset == bytes.count || bytes[offset] & 0xC0 != 0x80 else {
                throw AgentWorkflowError("Invalid workflow text offset.")
            }
            var end = min(bytes.count, offset + AgentWorkflowWire.textPageBytes)
            while end < bytes.count, bytes[end] & 0xC0 == 0x80 {
                end -= 1
            }
            guard let slice = String(bytes: bytes[offset..<end], encoding: .utf8) else {
                throw AgentWorkflowError("Workflow text is not valid UTF-8.")
            }
            return try ["text": OrbieAPIParameters.encode(AgentWorkflowTextPage(text: slice, nextOffset: end < bytes.count ? end : nil, totalBytes: bytes.count))]
        }
        // Automatic reviews can inspect receipts but cannot start a second task
        // via manual send, a preset, or a Workflow. Unconfirmed or failed sends
        // appended to record.messageIDs never lift a still-blocking review.
        if !["orbie.engines", "orbie.vocabulary.preset", "orbie.vocabulary.show", "orbie.vocabulary.snapshot", "orbie.workflows.validate", "orbie.workflows.backgroundResult", "orbie.schedules.list", "orbie.schedules.show", "orbie.schedules.history"].contains(method) {
            for id in record.messageIDs.reversed() {
                guard let item = try await interaction.store.message(id) else { continue }
                guard item.instance.matchesBinding(caller) else { break }
                if try await interaction.reviewBlocksWrites(item) {
                    throw AgentWorkflowError("Automatic Orbie reviews are read-only.")
                }
                if item.nativeEvent != nil {
                    break
                }
            }
        }
        if method == "orbie.agents.stopWaiting" {
            try OrbieAPIParameters.only(p, ["id", "messageID"])
            let id = try OrbieAPIParameters.string(p, "id")
            let messageID = try OrbieAPIParameters.uuid(p, "messageID")
            if !index.agents.contains(where: { ($0.id == id || $0.previousChatIDs?.contains(id) == true) && $0.messageIDs.contains(messageID) }) {
                let message = try await interaction.store.delegatedMessage(messageID, target: id, parents: record.messageIDs)
                let chain = try await interaction.store.verifiedRetryChain(of: message)
                guard !chain.failedLink else {
                    throw AgentWorkflowError("This delegated request's retry history could not be verified.")
                }
                let latest = chain.latest
                try await interaction.stopWaiting(latest.id, expectedInstance: latest.instance)
                return ["messageID": .string(latest.id.uuidString), "nativeAgentStopped": .bool(false)]
            }
        }
        if method == "orbie.workflows.start" {
            let requestID = try OrbieAPIParameters.uuid(p, "requestID")
            _ = try await interaction.store.recoverableReplies()
            let owner = await interaction.store.delegationOwners[requestID]
            let existingRun = try await workflows()?.runs.contains { $0.id == requestID } ?? false
            let explicit = try p["parentMessageID"].map { _ in try OrbieAPIParameters.uuid(p, "parentMessageID") }
            var parent: UUID?
            if let owner {
                guard record.messageIDs.contains(owner), explicit == nil || explicit == owner else {
                    throw AgentWorkflowError("This request ID belongs to a different Orbie request.")
                }
                parent = owner
            } else if let explicit {
                guard record.messageIDs.last == explicit else { throw AgentWorkflowError("Use the current Orbie message ID.") }
                parent = explicit
            } else if !existingRun, let last = record.messageIDs.last, let message = try await interaction.store.message(last), message.acceptsDelegation(from: caller) {
                parent = last
            }
            if let parent {
                var params = p
                params["parentMessageID"] = .string(parent.uuidString)
                return try await manage(.init(id: request.id, method: method, params: params), caller)
            }
        }
        return try await manage(request, caller)
    }

    private func summary(_ agent: OrbiterRecord, instances: [AgentWorkflowInstance]) async throws -> [OrbieAgentSummary] {
        let latest = try await interaction.store.messages(agent.messageIDs, limit: 1)
        let result = try await interaction.store.latestAnswer(agent.messageIDs)
        var summaries = OrbieAgentCatalog.summaries(agents: [agent], messages: latest + [result].compactMap { $0 }.filter { item in !latest.contains { $0.id == item.id } }, instances: instances)
        if agent.bot?.effectiveState == .disabled {
            summaries[0].availability = "This Orbiter is disabled."
        } else if let id = agent.agentID {
            summaries[0].availability = try await interaction.availability(id)
        }
        return summaries
    }

    private func page(_ values: [JSONValue], key: String, offset: Int, limit: Int) -> [String: JSONValue] {
        pageResults(Array(values.dropFirst(offset).prefix(limit)), key: key, offset: offset, total: values.count)
    }

    private func pageResults(_ items: [JSONValue], key: String, offset: Int, total: Int) -> [String: JSONValue] {
        [key: .array(items), "nextOffset": offset + items.count < total ? .int(offset + items.count) : .null]
    }

    private func denied(_ id: String) -> JSONRPCResponse {
        .init(id: id, error: .init(code: "orbie_denied", message: "Only this Host's verified, enabled Orbie conversation may manage Agents and Workflows."))
    }
}

package struct OrbieDiscoveredAgent: Codable {
    package let id: String
    package let title: String
    package let project: String
    package let pluginID: String
    package let conversationID: String
    package let runtimeID: String
    package let state: String
    package var availability: String?
    package var modelSelection: AgentModelSelection?
    package var room: String?
    package var customDescription: String?
    package var inOrbieRoom: Bool?
    package var gitWorktreePath: String?
    package var gitBranch: String?
    package let associated: Bool
    package let instanceID: UUID
    package let target: AgentWorkflowTarget

    package func matches(_ instance: AgentWorkflowInstance) -> Bool {
        target.agentID == instance.agentID && instanceID == instance.id && runtimeID == instance.processRuntimeID
            && pluginID == instance.pluginID && conversationID == instance.conversationID
            && project == instance.workingDirectory && id == "\(instance.hostID.uuidString)/\(instance.agentID.paneID.uuidString)"
    }

    package init(
        instance: AgentWorkflowInstance,
        associated: Bool,
        modelSelection: AgentModelSelection? = nil,
        room: String? = nil,
        customDescription: String? = nil,
        inOrbieRoom: Bool? = nil,
        gitWorktreePath: String? = nil,
        gitBranch: String? = nil
    ) {
        self.id = "\(instance.hostID.uuidString)/\(instance.agentID.paneID.uuidString)"
        self.title = instance.displayName
        self.project = instance.workingDirectory
        self.pluginID = instance.pluginID
        self.conversationID = instance.conversationID
        self.runtimeID = instance.processRuntimeID
        self.state = instance.readiness.rawValue
        self.modelSelection = modelSelection
        self.room = room
        self.customDescription = customDescription
        self.inOrbieRoom = inOrbieRoom
        self.gitWorktreePath = gitWorktreePath
        self.gitBranch = gitBranch
        self.associated = associated
        self.instanceID = instance.id
        self.target = instance.target
    }
}

package struct OrbieMessageSummary: Codable, Equatable, Sendable {
    package let id: UUID
    package let status: AgentWorkflowInvocationStatus
    package let createdAt: Date
    package let completedAt: Date?
    package let text: String
    package let answer: String?
    package let issue: String?
    package let truncated: Bool
    package let retryOf: UUID?
    package let recovery: RichChatMessage.Recovery?
    package let nativeAccepted: Bool
    package init(_ message: AgentMessage) {
        self.retryOf = message.retryOf
        self.recovery = message.recovery
        self.nativeAccepted = message.nativeEvent != nil
        self.id = message.id
        self.status = message.status
        self.createdAt = message.createdAt
        self.completedAt = message.completedAt
        self.text = OrbieAgentCatalog.bounded(message.text, bytes: 2_000)
        self.answer = message.answer.map(OrbieAgentCatalog.replyExcerpt)
        self.issue = message.issue.map { OrbieAgentCatalog.bounded($0, bytes: 2_000) }
        self.truncated = message.text.utf8.count > 2_000 || (message.answer?.utf8.count ?? 0) > 6_000
    }
}

package enum OrbieAPIParameters {
    package static func only(_ params: [String: JSONValue], _ keys: Set<String>) throws {
        guard Set(params.keys).isSubset(of: keys) else { throw AgentWorkflowError("Unsupported parameters. Caller identity and target overrides are not accepted.") }
    }

    package static func string(_ params: [String: JSONValue], _ key: String) throws -> String {
        guard let value = params[key]?.stringValue, !value.isEmpty else { throw AgentWorkflowError("Expected \(key).") }
        return value
    }

    package static func uuid(_ params: [String: JSONValue], _ key: String) throws -> UUID {
        guard let id = try UUID(uuidString: string(params, key)) else { throw AgentWorkflowError("Expected a UUID for \(key).") }
        return id
    }

    package static func encode(_ value: some Encodable) throws -> JSONValue {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return try JSONDecoder().decode(JSONValue.self, from: encoder.encode(value))
    }
}
