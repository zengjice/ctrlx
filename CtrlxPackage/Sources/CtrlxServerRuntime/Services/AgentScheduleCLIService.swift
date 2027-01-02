#if os(macOS)
    import CtrlxNetworking
    import CtrlxPluginProtocol
    import CtrlxServerCore
    import CtrlxServerWorkflows
    import Dependencies
    import Foundation

    /// Layered CLI authorization & RPC dispatcher for `schedule.*` (D4):
    /// - Tier 0 (`.generalLocal`): `schedule.list`, `schedule.show`, `schedule.history`.
    /// - Tier 1 (`.selfAgent`): verified live coding Agent may create/update/enable/disable/delete/run_now
    ///   ONLY its own `.agentSelf` plain-text message schedules for its current active conversation.
    /// - Tier 3A (`.operatorStandard`): local non-Agent operators may manage all Host schedules and
    ///   perform remote `--host` schedule mutations.
    /// - Orbie automatic review read-only enforcement ALSO applies to general `schedule.*` write entrypoints.
    @MainActor
    package enum AgentScheduleCLIService {
        package nonisolated static let methods: [String] = [
            "schedule.list",
            "schedule.show",
            "schedule.history",
            "schedule.create",
            "schedule.update",
            "schedule.enable",
            "schedule.disable",
            "schedule.delete",
            "schedule.run_now",
        ]

        package nonisolated static func isReadOnly(_ method: String) -> Bool {
            ["schedule.list", "schedule.show", "schedule.history"].contains(method)
        }

        package static func handle(
            _ request: JSONRPCRequest,
            peer: PluginIngressPeer?,
            coordinator: AppCoordinator
        ) async -> JSONRPCResponse {
            await handle(
                request,
                peer: peer,
                authorizer: coordinator.makeCLICallerAuthorizer(),
                isRemoteHost: false,
                resolveHostID: {
                    @Dependency(HostIdentityClient.self) var identityClient
                    return try await identityClient.load()
                },
                isOrbieAutoReviewActive: { callerPeer in
                    guard let queries = coordinator.orbieQueries else { return false }
                    return try await queries.isAutomaticReviewActive(for: callerPeer)
                },
                resolveSelfAgentCaller: { callerPeer in
                    guard let catalog = coordinator.agentRuntimeCatalog else {
                        throw CLICallerAuthorizationError(code: "agent_denied", message: "The Agent directory is unavailable.")
                    }
                    let instances = try await catalog.snapshot(refresh: true)
                    let matches = instances.filter {
                        callerPeer.contains(processID: $0.processID, runtimeID: $0.processRuntimeID)
                    }
                    guard matches.count == 1, let candidate = matches.first else {
                        throw CLICallerAuthorizationError(
                            code: "agent_denied",
                            message: "Could not uniquely verify the calling Agent process for self-schedule management."
                        )
                    }
                    let live = try await coordinator.inspectWorkflowInstance(candidate, verifyNativeWriter: true)
                    guard live.matchesBinding(candidate), !live.conversationID.isEmpty else {
                        throw CLICallerAuthorizationError(
                            code: "agent_denied",
                            message: "The calling Agent must have a verified active conversation to manage self schedules."
                        )
                    }
                    return live
                },
                perform: { command, scope in
                    try await coordinator.handleAgentScheduleRequest(command, ownerScope: scope)
                }
            )
        }

        package static func handle(
            _ request: JSONRPCRequest,
            peer: PluginIngressPeer?,
            authorizer: CLICallerAuthorizer,
            isRemoteHost: Bool,
            resolveHostID: @escaping @MainActor () async throws -> UUID,
            isOrbieAutoReviewActive: @escaping @MainActor @Sendable (PluginIngressPeer) async throws -> Bool = { _ in false },
            resolveSelfAgentCaller: @escaping @MainActor @Sendable (PluginIngressPeer) async throws -> AgentWorkflowInstance = { _ in
                throw CLICallerAuthorizationError(code: "agent_denied", message: "Cannot verify the calling Agent.")
            },
            now: @escaping @Sendable () -> Date = { Date() },
            timeZone: @escaping @Sendable () -> TimeZone = { .autoupdatingCurrent },
            perform: @escaping @MainActor (ManageAgentSchedules, AgentScheduleOwnerScope) async throws -> AgentScheduleResponse
        ) async -> JSONRPCResponse {
            do {
                let result = try await execute(
                    request,
                    peer: peer,
                    authorizer: authorizer,
                    isRemoteHost: isRemoteHost,
                    resolveHostID: resolveHostID,
                    isOrbieAutoReviewActive: isOrbieAutoReviewActive,
                    resolveSelfAgentCaller: resolveSelfAgentCaller,
                    now: now,
                    timeZone: timeZone,
                    perform: perform
                )
                return .init(id: request.id, result: result)
            } catch let error as CLICallerAuthorizationError {
                return .init(id: request.id, error: .init(code: error.code, message: error.message))
            } catch let error as CLIRemoteHostBridge.BridgeError {
                return .init(id: request.id, error: .init(code: error.code, message: error.message))
            } catch let error as AgentScheduleError {
                return .init(id: request.id, error: .init(code: error.code, message: error.message))
            } catch {
                return .init(id: request.id, error: .init(code: "schedule_failed", message: error.localizedDescription))
            }
        }

        private static func execute(
            _ request: JSONRPCRequest,
            peer: PluginIngressPeer?,
            authorizer: CLICallerAuthorizer,
            isRemoteHost: Bool,
            resolveHostID: @escaping @MainActor () async throws -> UUID,
            isOrbieAutoReviewActive: @escaping @MainActor @Sendable (PluginIngressPeer) async throws -> Bool,
            resolveSelfAgentCaller: @escaping @MainActor @Sendable (PluginIngressPeer) async throws -> AgentWorkflowInstance,
            now: @escaping @Sendable () -> Date,
            timeZone: @escaping @Sendable () -> TimeZone,
            perform: @escaping @MainActor (ManageAgentSchedules, AgentScheduleOwnerScope) async throws -> AgentScheduleResponse
        ) async throws -> [String: JSONValue] {
            let method = request.method
            var p = request.params
            if isRemoteHost || p["host"] == .string("local") {
                p.removeValue(forKey: "host")
            }

            guard Self.methods.contains(method) else {
                throw AgentScheduleError("Unknown schedule method '\(method)'.", code: "method_not_found")
            }

            // Tier 0 reads (`list`, `show`, `history`): allowed locally and on paired capable remote Hosts.
            if Self.isReadOnly(method) {
                try await authorizer.authorize(.generalLocal, peer: peer)
                switch method {
                case "schedule.list":
                    try AgentScheduleRPCCodec.assertAllowedKeys(p, allowed: [])
                    let response = try await perform(.init(.list), .operatorManaged)
                    return try AgentScheduleRPCCodec.encodeResponse(response)
                case "schedule.show":
                    try AgentScheduleRPCCodec.assertAllowedKeys(p, allowed: ["id"])
                    let id = try AgentScheduleRPCCodec.requireUUID(p, "id")
                    let response = try await perform(.init(.show(id: id)), .operatorManaged)
                    return try AgentScheduleRPCCodec.encodeResponse(response)
                case "schedule.history":
                    try AgentScheduleRPCCodec.assertAllowedKeys(p, allowed: ["id"])
                    let id = try AgentScheduleRPCCodec.requireUUID(p, "id")
                    let response = try await perform(.init(.history(id: id)), .operatorManaged)
                    return try AgentScheduleRPCCodec.encodeResponse(response)
                default:
                    throw AgentScheduleError("Unknown schedule read method '\(method)'.", code: "method_not_found")
                }
            }

            // Write operations:
            let callerScope: AgentScheduleOwnerScope
            let selfAgentID: AgentID?

            if isRemoteHost {
                // TC32: Remote `--host` schedule mutations are strictly Tier 3A Operator only!
                try await authorizer.authorize(.operatorStandard, peer: peer)
                callerScope = .operatorManaged
                selfAgentID = nil
            } else {
                guard let peer else {
                    throw CLICallerAuthorizationError(
                        code: "operator_only",
                        message: "Cannot verify the calling process identity on the CtrlX socket."
                    )
                }
                // D4 / TC31: Orbie automatic reviews are strictly read-only even on general `schedule.*` entrypoints!
                if try await isOrbieAutoReviewActive(peer) {
                    throw CLICallerAuthorizationError(
                        code: "orbie_read_only",
                        message: "Automatic Orbie reviews are read-only."
                    )
                }

                if await authorizer.isManagedAgentCaller(peer) {
                    // Tier 1: live-verified calling Agent, self-only plain-text messages.
                    let caller = try await resolveSelfAgentCaller(peer)
                    callerScope = .agentSelf(
                        agentID: caller.agentID,
                        pluginID: caller.pluginID,
                        conversationID: caller.conversationID
                    )
                    selfAgentID = caller.agentID
                } else {
                    // Tier 3A: non-Agent local operator (must have operatorCLIEnabled).
                    try await authorizer.authorize(.operatorStandard, peer: peer)
                    callerScope = .operatorManaged
                    selfAgentID = nil
                }
            }

            let hostID = try await resolveHostID()

            switch method {
            case "schedule.create":
                let draft = try AgentScheduleRPCCodec.parseCreateDraft(
                    p,
                    defaultSelfAgentID: selfAgentID,
                    now: now(),
                    timeZone: timeZone()
                )
                let response = try await perform(.init(.create(draft: draft), expectedHostID: hostID), callerScope)
                return try AgentScheduleRPCCodec.encodeResponse(response)

            case "schedule.update":
                try AgentScheduleRPCCodec.assertUpdateAllowedKeys(p)
                let id = try AgentScheduleRPCCodec.requireUUID(p, "id")
                let revision = try AgentScheduleRPCCodec.requireRevision(p)
                let currentResp = try await perform(.init(.show(id: id), expectedHostID: hostID), callerScope)
                guard let existing = currentResp.schedule else {
                    throw AgentScheduleError("Schedule was not found.", code: "not_found")
                }
                // R4: Bind pre-merge ownership check to exact requested revision before merging partial fields.
                guard existing.revision == revision else {
                    throw AgentScheduleError(
                        "Schedule changed on the Host (expected revision \(revision), current \(existing.revision)). Reload and try again.",
                        code: "revision_conflict"
                    )
                }
                // Verify ownership + action envelope BEFORE merging partial fields so unauthorized callers cannot probe/mutate (R4).
                if case let .agentSelf(ownerID, ownerPlugin, ownerConv) = callerScope {
                    guard existing.ownerScope.matchesAgentSelf(agentID: ownerID, pluginID: ownerPlugin, conversationID: ownerConv),
                          case let .sendAgentMessage(existingMsg) = existing.action,
                          existingMsg.agentID == ownerID,
                          existingMsg.expectedPluginID == ownerPlugin,
                          existingMsg.expectedConversationID == ownerConv else {
                        throw AgentScheduleError(
                            "Agents may only manage their own self-created schedules for their current active conversation.",
                            code: "permission_denied"
                        )
                    }
                }
                let draft = try AgentScheduleRPCCodec.parseUpdateDraft(
                    p,
                    merging: existing,
                    defaultSelfAgentID: selfAgentID,
                    now: now(),
                    timeZone: timeZone()
                )
                let response = try await perform(
                    .init(.update(id: id, expectedRevision: revision, draft: draft), expectedHostID: hostID),
                    callerScope
                )
                return try AgentScheduleRPCCodec.encodeResponse(response)

            case "schedule.enable":
                try AgentScheduleRPCCodec.assertAllowedKeys(p, allowed: ["id", "revision", "reconfirm"])
                let id = try AgentScheduleRPCCodec.requireUUID(p, "id")
                let revision = try AgentScheduleRPCCodec.requireRevision(p)
                let reconfirm = p["reconfirm"]?.boolValue ?? false
                if p["reconfirm"] != nil && p["reconfirm"]?.boolValue == nil {
                    throw AgentScheduleError("Parameter 'reconfirm' must be a boolean.", code: "invalid_params")
                }
                let response = try await perform(
                    .init(.setEnabled(id: id, expectedRevision: revision, enabled: true, reconfirm: reconfirm), expectedHostID: hostID),
                    callerScope
                )
                return try AgentScheduleRPCCodec.encodeResponse(response)

            case "schedule.disable":
                try AgentScheduleRPCCodec.assertAllowedKeys(p, allowed: ["id", "revision"])
                let id = try AgentScheduleRPCCodec.requireUUID(p, "id")
                let revision = try AgentScheduleRPCCodec.requireRevision(p)
                let response = try await perform(
                    .init(.setEnabled(id: id, expectedRevision: revision, enabled: false, reconfirm: false), expectedHostID: hostID),
                    callerScope
                )
                return try AgentScheduleRPCCodec.encodeResponse(response)

            case "schedule.delete":
                try AgentScheduleRPCCodec.assertAllowedKeys(p, allowed: ["id", "revision"])
                let id = try AgentScheduleRPCCodec.requireUUID(p, "id")
                let revision = try AgentScheduleRPCCodec.requireRevision(p)
                let response = try await perform(
                    .init(.delete(id: id, expectedRevision: revision), expectedHostID: hostID),
                    callerScope
                )
                return try AgentScheduleRPCCodec.encodeResponse(response)

            case "schedule.run_now":
                try AgentScheduleRPCCodec.assertAllowedKeys(p, allowed: ["id", "revision"])
                let id = try AgentScheduleRPCCodec.requireUUID(p, "id")
                let revision = try AgentScheduleRPCCodec.requireRevision(p)
                let response = try await perform(
                    .init(.runNow(id: id, expectedRevision: revision), expectedHostID: hostID),
                    callerScope
                )
                return try AgentScheduleRPCCodec.encodeResponse(response)

            default:
                throw AgentScheduleError("Unknown schedule method '\(method)'.", code: "method_not_found")
            }
        }
    }
#endif
