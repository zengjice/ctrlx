#if os(macOS)
    import CtrlxServerCore
    import CtrlxServerWorkflows
    import CtrlxCore
    import CtrlxNetworking
    import CtrlxPluginProtocol
    import Dependencies
    import Foundation

    /// Operator-facing Orbiter Bot & main Orbie management CLI methods
    /// (Tier 0 read, Tier 3A non-Agent operator write). Separate from Tier 2
    /// `ctrlx orbie` commands so managed Agents cannot hijack or mutate Orbiters.
    @MainActor
    package enum OrbiterCLIService {
        package nonisolated static let methods: [String] = [
            "orbiter.list",
            "orbiter.show",
            "orbiter.directory",
            "orbiter.settings",
            "orbiter.history",
            "orbiter.draft",
            "orbiter.prepare",
            "orbiter.save",
            "orbiter.set_state",
            "orbiter.run_now",
            "orbiter.clear_baseline",
            "orbiter.send",
            "orbiter.restore",
            "orbiter.open",
            "orbiter.dismiss_suggestion",
            "orbiter.main.status",
            "orbiter.main.set_enabled",
            "orbiter.main.create",
            "orbiter.main.reset",
            "orbiter.main.clear_unstarted",
        ]

        /// Safe encoded byte budget for `orbiter.history` responses so multi-page
        /// results stay strictly below the CLI's 1 MiB `SocketClient` frame limit
        /// even with JSON-RPC and remote-host envelopes (R62).
        package nonisolated static let historyResponseByteBudget = 960 * 1_024

        package static func handle(
            _ request: JSONRPCRequest,
            peer: PluginIngressPeer?,
            coordinator: AppCoordinator
        ) async -> JSONRPCResponse {
            await handle(
                request,
                peer: peer,
                authorizer: coordinator.makeCLICallerAuthorizer(),
                resolveHostID: {
                    @Dependency(HostIdentityClient.self) var identityClient
                    return try await identityClient.load()
                },
                perform: { command in
                    try await coordinator.handleOrbieChat(command)
                }
            )
        }

        package static func handle(
            _ request: JSONRPCRequest,
            peer: PluginIngressPeer?,
            authorizer: CLICallerAuthorizer,
            resolveHostID: @escaping @MainActor () async throws -> UUID,
            perform: @escaping @MainActor (ManageOrbieChat) async throws -> OrbieChatResponse
        ) async -> JSONRPCResponse {
            do {
                let result = try await execute(
                    request,
                    peer: peer,
                    authorizer: authorizer,
                    resolveHostID: resolveHostID,
                    perform: perform
                )
                return .init(id: request.id, result: result)
            } catch let error as CLICallerAuthorizationError {
                return .init(id: request.id, error: .init(code: error.code, message: error.message))
            } catch let error as APIError {
                let code = switch error {
                case .notFound: "not_found"
                case .invalidParams: "invalid_params"
                }
                return .init(id: request.id, error: .init(code: code, message: error.localizedDescription))
            } catch {
                return .init(id: request.id, error: .init(code: "orbiter_failed", message: error.localizedDescription))
            }
        }

        private static func execute(
            _ request: JSONRPCRequest,
            peer: PluginIngressPeer?,
            authorizer: CLICallerAuthorizer,
            resolveHostID: @escaping @MainActor () async throws -> UUID,
            perform: @escaping @MainActor (ManageOrbieChat) async throws -> OrbieChatResponse
        ) async throws -> [String: JSONValue] {
            let p = request.params

            func expectedMutationHostID() async throws -> UUID {
                if let explicit = try optionalUUID(p, "expected_host_id") {
                    return explicit
                }
                return try await resolveHostID()
            }

            switch request.method {
            case "orbiter.list",
                 "orbiter.directory":
                let offset = p["offset"]?.intValue ?? 0
                let response = try await perform(.init(.orbiterDirectory(offset: offset)))
                return try encodeOrbieResponse(response)

            case "orbiter.show",
                 "orbiter.settings":
                let resolvedID: String
                if let explicitID = p["id"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines), !explicitID.isEmpty {
                    resolvedID = explicitID
                } else if request.method == "orbiter.settings" {
                    let dirResponse = try await perform(.init(.orbiterDirectory(offset: 0)))
                    // Exclude disabled bots when auto-resolving an omitted `<id>`; legacy
                    // entries without an explicit `state` default to `.active` (R59).
                    let activeBots = (dirResponse.directory?.bots ?? []).filter { ($0.state ?? .active) == .active }
                    guard activeBots.count == 1, let sole = activeBots.first else {
                        throw APIError.invalidParams(
                            activeBots.isEmpty
                                ? "No active Orbiters found. Pass an explicit <id> from `ctrlx orbiter list`."
                                : "Found \(activeBots.count) active Orbiters. Specify `<id>` from `ctrlx orbiter list`."
                        )
                    }
                    resolvedID = sole.id
                } else {
                    throw APIError.invalidParams("id is required.")
                }
                let response = try await perform(.init(.orbiterSettings(id: resolvedID)))
                var encoded = try encodeOrbieResponse(response)
                encoded["conversation_id"] = .string(response.bot?.conversationID ?? resolvedID)
                return encoded

            case "orbiter.history":
                let id = try requireString(p, "id")
                let endingAt = try optionalUUID(p, "ending_at")
                if let rawLimit = p["limit"]?.intValue {
                    guard rawLimit >= 1 else {
                        throw APIError.invalidParams("limit must be >= 1.")
                    }
                    let targetLimit = min(rawLimit, 500)
                    var firstResponse = try await perform(.init(.snapshot(conversationID: id, endingAt: endingAt)))
                    guard var snapshot = firstResponse.snapshot else {
                        return try encodeOrbieResponse(firstResponse)
                    }
                    var collected = snapshot.messages
                    var nextOlderCursor = snapshot.olderPageEndID
                    var seenCursors = Set<UUID>()
                    var fetchedPages = 1
                    let maxPages = 20
                    while collected.count < targetLimit, let cursor = nextOlderCursor, fetchedPages < maxPages, seenCursors.insert(cursor).inserted {
                        // Stop paging before fetching additional pages once encoded size
                        // already reaches the safe CLI frame budget (R62).
                        if encodedHistorySize(base: firstResponse, snapshot: snapshot, messages: collected, olderPageEndID: nextOlderCursor) >= historyResponseByteBudget {
                            break
                        }
                        let olderResp = try await perform(.init(.snapshot(conversationID: id, endingAt: cursor)))
                        fetchedPages += 1
                        guard let olderSnap = olderResp.snapshot, !olderSnap.messages.isEmpty else {
                            nextOlderCursor = olderResp.snapshot?.olderPageEndID
                            break
                        }
                        let existingIDs = Set(collected.map(\.id))
                        let fresh = olderSnap.messages.filter { !existingIDs.contains($0.id) }
                        if fresh.isEmpty {
                            nextOlderCursor = olderSnap.olderPageEndID
                            break
                        }
                        collected = fresh + collected
                        nextOlderCursor = olderSnap.olderPageEndID
                    }
                    if collected.count > targetLimit {
                        let dropCount = collected.count - targetLimit
                        nextOlderCursor = collected[dropCount - 1].id
                        collected = Array(collected[dropCount...])
                    }
                    trimHistoryToByteBudget(
                        base: firstResponse,
                        snapshot: snapshot,
                        messages: &collected,
                        olderPageEndID: &nextOlderCursor,
                        byteBudget: historyResponseByteBudget
                    )
                    snapshot.messages = collected
                    snapshot.olderPageEndID = nextOlderCursor
                    firstResponse.snapshot = snapshot
                    return try encodeOrbieResponse(firstResponse)
                }
                var response = try await perform(.init(.snapshot(conversationID: id, endingAt: endingAt)))
                if var snapshot = response.snapshot {
                    var messages = snapshot.messages
                    var olderCursor = snapshot.olderPageEndID
                    trimHistoryToByteBudget(
                        base: response,
                        snapshot: snapshot,
                        messages: &messages,
                        olderPageEndID: &olderCursor,
                        byteBudget: historyResponseByteBudget
                    )
                    snapshot.messages = messages
                    snapshot.olderPageEndID = olderCursor
                    response.snapshot = snapshot
                }
                return try encodeOrbieResponse(response)

            case "orbiter.draft":
                let id = try requireString(p, "id")
                let messageID: UUID
                if let explicit = try optionalUUID(p, "message_id") {
                    messageID = explicit
                } else {
                    // Walk across older pages to verify conversation-wide uniqueness,
                    // stopping as soon as a second candidate appears or failing closed if
                    // pagination exceeds the scan budget (R61).
                    var candidates: [UUID] = []
                    var seenMessageIDs = Set<UUID>()
                    var seenCursors = Set<UUID>()
                    var nextCursor: UUID?
                    var fetchedPages = 0
                    let maxPages = 20
                    while fetchedPages < maxPages {
                        let snapResp = try await perform(.init(.snapshot(conversationID: id, endingAt: nextCursor)))
                        fetchedPages += 1
                        guard let snap = snapResp.snapshot else {
                            nextCursor = nil
                            break
                        }
                        for msg in snap.messages where seenMessageIDs.insert(msg.id).inserted {
                            // Require Host-authoritative `isVerifiedBotReply` metadata so preview-truncated
                            // verified replies are counted and legacy Hosts fail closed (R61).
                            guard let verified = msg.isVerifiedBotReply else {
                                throw APIError.invalidParams(
                                    "This Host does not report verified reply metadata in history snapshots. Pass --message-id <uuid> from `ctrlx orbiter history \(id)`."
                                )
                            }
                            if verified {
                                candidates.append(msg.id)
                                if candidates.count >= 2 {
                                    break
                                }
                            }
                        }
                        if candidates.count >= 2 {
                            break
                        }
                        guard let older = snap.olderPageEndID, seenCursors.insert(older).inserted else {
                            nextCursor = nil
                            break
                        }
                        nextCursor = older
                    }
                    if candidates.count >= 2 {
                        throw APIError.invalidParams(
                            "Found multiple candidate messages in '\(id)'. Pass --message-id <uuid> from `ctrlx orbiter history \(id)`."
                        )
                    }
                    if nextCursor != nil {
                        throw APIError.invalidParams(
                            "Conversation '\(id)' exceeds the automatic draft scan limit (\(maxPages) pages). Pass --message-id <uuid> from `ctrlx orbiter history \(id)`."
                        )
                    }
                    guard let sole = candidates.first else {
                        throw APIError.invalidParams(
                            "No verified reply message found in '\(id)'. Pass --message-id <uuid> from `ctrlx orbiter history \(id)`."
                        )
                    }
                    messageID = sole
                }
                let response = try await perform(.init(.orbiterDraft(conversationID: id, messageID: messageID)))
                return try encodeOrbieResponse(response)

            case "orbiter.main.status":
                let response = try await perform(.init(.snapshot(conversationID: OrbieChatWire.mainConversation, endingAt: nil)))
                return try encodeOrbieResponse(response)

            case "orbiter.prepare":
                try await authorizer.authorize(.operatorStandard, peer: peer)
                let id = try requireString(p, "id")
                let revision = try requireRevision(p)
                let hostID = try await expectedMutationHostID()
                let response = try await perform(.init(.prepareBot(id: id, revision: revision), expectedHostID: hostID))
                return try encodeOrbieResponse(response)

            case "orbiter.save":
                try await authorizer.authorize(.operatorStandard, peer: peer)
                guard let botValue = p["bot"] else {
                    throw APIError.invalidParams("bot JSON object is required.")
                }
                let bot = try botValue.decode(OrbiterBot.self)
                let hostID = try await expectedMutationHostID()
                let response = try await perform(.init(.saveBot(bot), expectedHostID: hostID))
                return try encodeOrbieResponse(response)

            case "orbiter.set_state":
                try await authorizer.authorize(.operatorStandard, peer: peer)
                let id = try requireString(p, "id")
                let revision = try requireRevision(p)
                let stateRaw = try requireString(p, "state")
                guard let state = OrbiterBot.State(rawValue: stateRaw) else {
                    throw APIError.invalidParams("Unknown bot state '\(stateRaw)'. Use active, disabled, archived, or deleted.")
                }
                let hostID = try await expectedMutationHostID()
                let response = try await perform(.init(.changeBotState(id: id, revision: revision, state: state), expectedHostID: hostID))
                return try encodeOrbieResponse(response)

            case "orbiter.run_now":
                try await authorizer.authorize(.operatorStandard, peer: peer)
                let id = try requireString(p, "id")
                let revision = try requireRevision(p)
                let messageID = try optionalUUID(p, "message_id") ?? UUID()
                let hostID = try await expectedMutationHostID()
                let response = try await perform(.init(.runBotNow(id: id, revision: revision, messageID: messageID), expectedHostID: hostID))
                var encoded = try encodeOrbieResponse(response)
                encoded["message_id"] = .string(messageID.uuidString)
                return encoded

            case "orbiter.clear_baseline":
                try await authorizer.authorize(.operatorStandard, peer: peer)
                let id = try requireString(p, "id")
                let revision = try requireRevision(p)
                let baselineID = try requireUUID(p, "expected_baseline_message_id")
                let hostID = try await expectedMutationHostID()
                let response = try await perform(
                    .init(.clearBotBaseline(id: id, revision: revision, expectedBaselineMessageID: baselineID), expectedHostID: hostID)
                )
                return try encodeOrbieResponse(response)

            case "orbiter.send":
                try await authorizer.authorize(.operatorStandard, peer: peer)
                let id = try requireString(p, "id")
                let text = try requireString(p, "text")
                let messageID = try optionalUUID(p, "message_id") ?? UUID()
                let snapResponse = try await perform(.init(.snapshot(conversationID: id, endingAt: nil)))
                let hostID = try optionalUUID(p, "expected_host_id") ?? snapResponse.hostID
                guard let snapshot = snapResponse.snapshot else {
                    throw AgentWorkflowError("Refresh the conversation before sending.")
                }
                guard let instance = snapshot.instance ?? snapshot.replyInstance else {
                    throw AgentWorkflowError(snapshot.availability ?? "Prepare or restore this conversation before sending.")
                }
                if let expectedConversation = p["expected_conversation_id"]?.stringValue, !expectedConversation.isEmpty {
                    guard instance.conversationID == expectedConversation else {
                        throw AgentWorkflowError("The Agent conversation changed. Refresh before sending.")
                    }
                }
                if let expectedRuntime = p["expected_runtime_id"]?.stringValue, !expectedRuntime.isEmpty {
                    guard instance.processRuntimeID == expectedRuntime else {
                        throw AgentWorkflowError("The Agent process changed. Refresh before sending.")
                    }
                }
                let expectedCreationID = try optionalUUID(p, "expected_creation_id") ?? snapshot.creationID
                let expectedBotRevision = p["revision"]?.intValue ?? snapshot.botRevision
                let response = try await perform(
                    .init(
                        .send(conversationID: id, id: messageID, text: text),
                        expectedHostID: hostID,
                        expectedCreationID: expectedCreationID,
                        expectedInstance: instance,
                        expectedBotRevision: expectedBotRevision
                    )
                )
                var encoded = try encodeOrbieResponse(response)
                encoded["message_id"] = .string(messageID.uuidString)
                return encoded

            case "orbiter.restore":
                try await authorizer.authorize(.operatorStandard, peer: peer)
                let id = try requireString(p, "id")
                let expectedHostID: UUID
                let expectedCreationID: UUID?
                if id == OrbieChatWire.mainConversation {
                    let snapResp = try await perform(.init(.snapshot(conversationID: id, endingAt: nil)))
                    expectedHostID = try optionalUUID(p, "expected_host_id") ?? snapResp.hostID
                    expectedCreationID = try optionalUUID(p, "expected_creation_id") ?? snapResp.snapshot?.creationID
                } else {
                    expectedHostID = try await expectedMutationHostID()
                    expectedCreationID = try optionalUUID(p, "expected_creation_id")
                }
                let response = try await perform(
                    .init(.restore(conversationID: id), expectedHostID: expectedHostID, expectedCreationID: expectedCreationID)
                )
                return try encodeOrbieResponse(response)

            case "orbiter.open":
                try await authorizer.authorize(.operatorStandard, peer: peer)
                let id = try requireString(p, "id")
                let response = try await perform(.init(.snapshot(conversationID: id, endingAt: nil)))
                return try encodeOrbieResponse(response)

            case "orbiter.dismiss_suggestion":
                try await authorizer.authorize(.operatorStandard, peer: peer)
                let messageID = try requireUUID(p, "message_id")
                let hostID = try await expectedMutationHostID()
                let response = try await perform(.init(.dismissOrbiterSuggestion(messageID: messageID), expectedHostID: hostID))
                return try encodeOrbieResponse(response)

            case "orbiter.main.set_enabled":
                try await authorizer.authorize(.operatorStandard, peer: peer)
                guard let enabled = p["enabled"]?.boolValue else {
                    throw APIError.invalidParams("Boolean enabled parameter is required.")
                }
                let hostID = try await expectedMutationHostID()
                let response = try await perform(.init(.setEnabled(enabled), expectedHostID: hostID))
                return try encodeOrbieResponse(response)

            case "orbiter.main.create":
                try await authorizer.authorize(.operatorStandard, peer: peer)
                let pluginID = try requireString(p, "plugin_id")
                let providerID = p["provider_id"]?.stringValue
                let hostID = try await expectedMutationHostID()
                let response = try await perform(.init(.create(pluginID: pluginID, providerID: providerID), expectedHostID: hostID))
                return try encodeOrbieResponse(response)

            case "orbiter.main.reset":
                try await authorizer.authorize(.operatorStandard, peer: peer)
                let snapResp = try await perform(.init(.snapshot(conversationID: OrbieChatWire.mainConversation, endingAt: nil)))
                let hostID = try optionalUUID(p, "expected_host_id") ?? snapResp.hostID
                let creationID = try optionalUUID(p, "expected_creation_id") ?? snapResp.snapshot?.creationID
                let response = try await perform(.init(.reset, expectedHostID: hostID, expectedCreationID: creationID))
                return try encodeOrbieResponse(response)

            case "orbiter.main.clear_unstarted":
                try await authorizer.authorize(.operatorStandard, peer: peer)
                let snapResp = try await perform(.init(.snapshot(conversationID: OrbieChatWire.mainConversation, endingAt: nil)))
                let hostID = try optionalUUID(p, "expected_host_id") ?? snapResp.hostID
                let creationID = try optionalUUID(p, "expected_creation_id") ?? snapResp.snapshot?.creationID
                let response = try await perform(.init(.clearUnstarted, expectedHostID: hostID, expectedCreationID: creationID))
                return try encodeOrbieResponse(response)

            default:
                throw APIError.invalidParams("Unsupported orbiter method: \(request.method)")
            }
        }

        private static func requireString(_ p: [String: JSONValue], _ key: String) throws -> String {
            guard let raw = p[key]?.stringValue, !raw.isEmpty else {
                throw APIError.invalidParams("\(key) is required.")
            }
            return raw
        }

        private static func requireUUID(_ p: [String: JSONValue], _ key: String) throws -> UUID {
            guard let raw = p[key]?.stringValue, let id = UUID(uuidString: raw) else {
                throw APIError.invalidParams("\(key) must be a valid UUID.")
            }
            return id
        }

        private static func optionalUUID(_ p: [String: JSONValue], _ key: String) throws -> UUID? {
            guard let value = p[key], value != .null else { return nil }
            guard let raw = value.stringValue, let id = UUID(uuidString: raw) else {
                throw APIError.invalidParams("\(key) must be a valid UUID.")
            }
            return id
        }

        private static func requireRevision(_ p: [String: JSONValue]) throws -> Int {
            guard let revision = p["revision"]?.intValue, revision >= 1 else {
                throw APIError.invalidParams("revision >= 1 is required.")
            }
            return revision
        }

        private static func encodedHistorySize(
            base: OrbieChatResponse,
            snapshot: OrbieChatSnapshot,
            messages: [RichChatMessage],
            olderPageEndID: UUID?
        ) -> Int {
            var candidateSnap = snapshot
            candidateSnap.messages = messages
            candidateSnap.olderPageEndID = olderPageEndID
            var candidateResp = base
            candidateResp.snapshot = candidateSnap
            return (try? JSONEncoder().encode(candidateResp).count) ?? Int.max
        }

        private static func trimHistoryToByteBudget(
            base: OrbieChatResponse,
            snapshot: OrbieChatSnapshot,
            messages: inout [RichChatMessage],
            olderPageEndID: inout UUID?,
            byteBudget: Int
        ) {
            while messages.count > 1 {
                if encodedHistorySize(base: base, snapshot: snapshot, messages: messages, olderPageEndID: olderPageEndID) <= byteBudget {
                    return
                }
                let dropped = messages.removeFirst()
                olderPageEndID = dropped.id
            }
            // Guard the final remaining message too: a 512 KiB reply containing slashes or quotes
            // can escape past CLI's 1 MiB limit under default JSON encoding. Replace its preview
            // with a bounded stub while preserving ID, verification metadata, and `olderPageEndID`
            // so callers can always paginate past it without hitting `transport_error` (R62).
            if
                messages.count == 1,
                encodedHistorySize(base: base, snapshot: snapshot, messages: messages, olderPageEndID: olderPageEndID) > byteBudget,
                let only = messages.first {
                let issue = "This reply exceeds the CLI history frame limit. Open the Agent tab to read its full reply."
                let stub = RichChatMessage(
                    id: only.id,
                    text: AgentChatHistory.prefix(only.text, bytes: 256),
                    answer: nil,
                    activity: [],
                    pending: only.pending,
                    issue: issue,
                    actions: only.actions.filter { $0.id != "copy" },
                    source: only.source,
                    completionTurn: only.completionTurn,
                    recovery: only.recovery,
                    delegationReports: nil,
                    isVerifiedBotReply: only.isVerifiedBotReply
                )
                messages = [stub]
                if encodedHistorySize(base: base, snapshot: snapshot, messages: messages, olderPageEndID: olderPageEndID) > byteBudget {
                    messages = [RichChatMessage(
                        id: only.id,
                        text: AgentChatHistory.prefix(only.text, bytes: 128),
                        answer: nil,
                        activity: [],
                        pending: only.pending,
                        issue: issue,
                        actions: [],
                        isVerifiedBotReply: only.isVerifiedBotReply
                    )]
                }
            }
        }

        private static func encodeOrbieResponse(_ response: OrbieChatResponse) throws -> [String: JSONValue] {
            guard case let .object(dict) = try JSONValue(encoding: response) else {
                return try ["response": JSONValue(encoding: response)]
            }
            return dict
        }
    }
#endif
