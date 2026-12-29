#if os(macOS)
    import CtrlxCommon
    import CtrlxNetworking
    import CtrlxPluginProtocol
    import CtrlxVaultProtocol
    import Dependencies
    import Foundation

    /// Host-side handler for Agent Session Control Plane & lifecycle CLI methods.
    /// Reuses `AppCoordinator` services directly and enforces `CLICallerAuthorizer`
    /// boundaries so managed Agents cannot self-escalate privileges.
    @MainActor
    enum AgentControlCLIService {
        nonisolated static let methods: [String] = [
            "agent.inspect",
            "agent.title.sync",
            "agent.model.list",
            "agent.model.set",
            "agent.model.shortcuts",
            "agent.yolo.get",
            "agent.yolo.set",
            "agent.hooks.trust",
            "agent.mark_handled",
            "agent.restart",
            "agent.recover",
            "agent.handoff.retry",
            "agent.form.list",
            "agent.form.respond",
        ]

        static func handle(
            _ request: JSONRPCRequest,
            peer: PluginIngressPeer?,
            coordinator: AppCoordinator
        ) async -> JSONRPCResponse {
            do {
                let result = try await perform(request, peer: peer, coordinator: coordinator)
                return .init(id: request.id, result: result)
            } catch let error as CLICallerAuthorizationError {
                return .init(id: request.id, error: .init(code: error.code, message: error.message))
            } catch let error as APIError {
                let code = switch error {
                case .notFound: "not_found"
                case .invalidParams: "invalid_params"
                }
                return .init(id: request.id, error: .init(code: code, message: error.localizedDescription))
            } catch let error as VaultError {
                return .init(id: request.id, error: .init(code: error.errorCode, message: error.localizedDescription))
            } catch {
                return .init(id: request.id, error: .init(code: "agent_control_failed", message: error.localizedDescription))
            }
        }

        private static func perform(
            _ request: JSONRPCRequest,
            peer: PluginIngressPeer?,
            coordinator: AppCoordinator
        ) async throws -> [String: JSONValue] {
            let authorizer = coordinator.makeCLICallerAuthorizer()
            let p = request.params

            switch request.method {
            case "agent.inspect":
                let target = try await resolvePane(p["pane_id"]?.stringValue, coordinator: coordinator)
                let snapshot = HostRoomStateSnapshot.make(
                    windowManager: coordinator.windowManager,
                    editorManager: coordinator.editorSessionManager,
                    recovery: coordinator.workspaceRecovery
                )
                let pane = snapshot[target.paneId] ?? coordinator.windowManager.paneStates[target.paneId]
                return try encodeInspect(
                    paneID: target.paneId,
                    paneInfo: target.info,
                    identity: target.identity,
                    state: pane,
                    coordinator: coordinator
                )

            case "agent.title.sync":
                guard
                    let windowID = p["window_id"]?.stringValue, !windowID.isEmpty,
                    let title = p["title"]?.stringValue, !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                    let conversationID = p["conversation_id"]?.stringValue, !conversationID.isEmpty,
                    let runtimeID = p["runtime_id"]?.stringValue, !runtimeID.isEmpty else {
                    throw APIError.invalidParams("window_id, title, conversation_id, and runtime_id are required.")
                }
                let captured = try await coordinator.tmuxService.captureWorkspacePane(target: windowID)
                try await authorizeSelfOrOperator(
                    paneID: captured.info.paneId,
                    peer: peer,
                    authorizer: authorizer,
                    coordinator: coordinator
                )
                guard
                    let paneState = coordinator.windowManager.paneStates[captured.info.paneId],
                    let pluginID = paneState.agentSession?.pluginID ?? p["plugin_id"]?.stringValue else {
                    throw APIError.notFound("No active Agent session found in window '\(windowID)'.")
                }
                let controlTarget = AgentSessionControlTarget(
                    workspacePane: captured.identity,
                    pluginID: pluginID,
                    runtimeID: runtimeID,
                    conversationID: conversationID
                )
                let syncRequest = SyncAgentSessionTitle(
                    windowId: windowID,
                    expectedTitle: title,
                    target: controlTarget
                )
                let feedback = await coordinator.syncAgentSessionTitle(syncRequest, expectedWorkspacePane: captured.identity)
                return encodeRenameFeedback(feedback)

            case "agent.model.list":
                let target = try await resolvePane(p["pane_id"]?.stringValue, coordinator: coordinator)
                let refresh = p["refresh"]?.boolValue == true
                let controls = AgentModelControls(workspacePane: target.identity, refresh: refresh)
                let snapshot = try await coordinator.handleAgentModels(controls, paneID: target.paneId)
                return try encodeModelSnapshot(snapshot, paneID: target.paneId)

            case "agent.model.set":
                guard let model = p["model"]?.stringValue, !model.isEmpty else {
                    throw APIError.invalidParams("model is required.")
                }
                guard let expectedConversationID = p["expected_conversation_id"]?.stringValue, !expectedConversationID.isEmpty else {
                    throw APIError.invalidParams("expected_conversation_id is required to prevent cross-session miswrites.")
                }
                let target = try await resolvePane(p["pane_id"]?.stringValue, coordinator: coordinator)
                try await authorizeSelfOrOperator(
                    paneID: target.paneId,
                    peer: peer,
                    authorizer: authorizer,
                    coordinator: coordinator
                )
                let explicitRuntimeID = (p["expected_runtime_id"]?.stringValue ?? p["runtime_id"]?.stringValue)?
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                let resolvedRuntimeID: String?
                if let explicitRuntimeID, !explicitRuntimeID.isEmpty {
                    // Explicit caller runtime MUST pass through verbatim so a restarted process fails closed.
                    resolvedRuntimeID = explicitRuntimeID
                } else {
                    // Omitted runtime resolves strictly from the same verified conversation snapshot.
                    await coordinator.refreshAgentCommandIdentity()
                    if
                        let live = coordinator.windowManager.liveAgentControlTarget(forPane: target.paneId),
                        live.workspacePane.isSamePane(as: target.identity),
                        live.conversationID == expectedConversationID {
                        resolvedRuntimeID = live.runtimeID
                    } else if
                        let pane = coordinator.windowManager.paneStates[target.paneId],
                        pane.workspaceIdentity?.isSamePane(as: target.identity) == true,
                        pane.effectiveControlConversationID == expectedConversationID,
                        let binding = coordinator.windowManager.currentAgentBinding(forPane: target.paneId),
                        !binding.runtimeID.isEmpty {
                        resolvedRuntimeID = binding.runtimeID
                    } else {
                        throw AgentModelError("The active conversation changed. Reopen its model controls.")
                    }
                }
                let effort = p["effort"]?.stringValue
                let expectedSelection: AgentModelSelection? = if let expectedModel = p["expected_model"]?.stringValue, !expectedModel.isEmpty {
                    AgentModelSelection(model: expectedModel, effort: p["expected_effort"]?.stringValue)
                } else {
                    nil
                }
                let controls = AgentModelControls(
                    workspacePane: target.identity,
                    runtimeID: resolvedRuntimeID,
                    selection: AgentModelSelection(model: model, effort: effort),
                    expectedSelection: expectedSelection,
                    refresh: false,
                    expectedConversationID: expectedConversationID
                )
                let snapshot = try await coordinator.handleAgentModels(
                    controls,
                    paneID: target.paneId,
                    expectedConversationID: expectedConversationID
                )
                return try encodeModelSnapshot(snapshot, paneID: target.paneId)

            case "agent.model.shortcuts":
                try await authorizer.authorize(.operatorStandard, peer: peer)
                let target = try await resolvePane(p["pane_id"]?.stringValue, coordinator: coordinator)
                let hiddenModels = Set(arrayOfStrings(p["hidden_models"]) ?? [])
                let hiddenEfforts = Set(arrayOfStrings(p["hidden_efforts"]) ?? [])
                let req = SetAgentModelShortcuts(
                    pane: target.identity,
                    hidden: AgentModelShortcuts(models: hiddenModels, efforts: hiddenEfforts)
                )
                let prefs = try await coordinator.handleSetAgentModelShortcuts(req, paneID: target.paneId)
                return [
                    "pane_id": .string(target.paneId),
                    "hidden_models": .array(prefs.hidden.models.sorted().map(JSONValue.string)),
                    "hidden_efforts": .array(prefs.hidden.efforts.sorted().map(JSONValue.string)),
                    "revision": prefs.revision.map { .int(Int($0)) } ?? .null,
                ]

            case "agent.yolo.get":
                let target = try await resolvePane(p["pane_id"]?.stringValue, coordinator: coordinator)
                let state = coordinator.windowManager.paneStates[target.paneId]
                return [
                    "pane_id": .string(target.paneId),
                    "yolo_mode": .bool(state?.yoloMode ?? false),
                    "permission_mode": state?.permissionMode.map(JSONValue.string) ?? .null,
                ]

            case "agent.yolo.set":
                guard let enabled = p["enabled"]?.boolValue else {
                    throw APIError.invalidParams("Boolean 'enabled' parameter is required.")
                }
                let target = try await resolvePane(p["pane_id"]?.stringValue, coordinator: coordinator)
                if enabled {
                    let room = target.info.sessionName
                    try await authorizer.authorize(
                        .operatorHumanConfirmed(
                            title: "Enable YOLO Auto-Approve?",
                            message: "Allow CtrlX CLI to enable YOLO auto-approve on pane \(target.paneId) in room '\(room)'? Any currently open auto-approvable permission will also be approved."
                        ),
                        peer: peer
                    )
                } else {
                    try await authorizer.authorize(.operatorStandard, peer: peer)
                }
                guard
                    coordinator.windowManager.setYoloMode(
                        enabled: enabled,
                        for: target.paneId,
                        expectedWorkspacePane: target.identity
                    ) else {
                    throw APIError.notFound("The terminal changed. Select the restored terminal and try again.")
                }
                if
                    enabled,
                    let session = coordinator.windowManager.paneStates[target.paneId]?.agentSession,
                    case let .awaitingPermission(permission, requestID) = session.state,
                    permission.isAutoApprovable {
                    let originalPane = coordinator.windowManager.paneStates[target.paneId]
                    let delivered = await coordinator.deliverPluginResponse(
                        pluginID: session.pluginID,
                        sessionID: target.paneId,
                        requestID: requestID,
                        response: .permission(decision: .allow, appliedSuggestionID: nil),
                        expectedWorkspacePane: target.identity,
                        automatic: true
                    )
                    if
                        delivered,
                        let originalPane,
                        let context = try? PluginResponseContext(pluginID: session.pluginID, pane: originalPane, requestID: requestID),
                        (try? context.validate(pluginID: session.pluginID, paneID: target.paneId, pane: coordinator.windowManager.paneStates[target.paneId])) != nil {
                        coordinator.windowManager.applyState(
                            pluginID: session.pluginID,
                            sessionID: originalPane.claudeSessionID ?? target.paneId,
                            state: .working,
                            tmuxPane: target.paneId,
                            projectPath: nil
                        )
                    }
                }
                await coordinator.connectedViewerManager?.pushSessionStateToAll()
                await coordinator.broadcastBadgeDecreaseIfNeeded()
                return [
                    "pane_id": .string(target.paneId),
                    "yolo_mode": .bool(enabled),
                ]

            case "agent.hooks.trust":
                let target = try await resolvePane(p["pane_id"]?.stringValue, coordinator: coordinator)
                try await authorizer.authorize(
                    .operatorHumanConfirmed(
                        title: "Trust Agent Hooks?",
                        message: "Allow CtrlX CLI to approve pending Agent hooks on pane \(target.paneId) in room '\(target.info.sessionName)'?"
                    ),
                    peer: peer
                )
                let refreshIfTrusted = p["refresh_if_trusted"]?.boolValue ?? true
                let result = try await coordinator.handleTrustAgentHooks(
                    TrustAgentHooks(workspacePane: target.identity, refreshIfTrusted: refreshIfTrusted),
                    paneID: target.paneId
                )
                return [
                    "pane_id": .string(target.paneId),
                    "result": .string(result.rawValue),
                    "refreshed": .bool(refreshIfTrusted && result == .alreadyTrusted),
                ]

            case "agent.mark_handled":
                try await authorizer.authorize(.operatorStandard, peer: peer)
                let roomName = p["room"]?.stringValue ?? p["session_id"]?.stringValue
                var handledPanes: [String] = []
                if let roomName, !roomName.isEmpty {
                    let panes = coordinator.windowManager.paneStates.values.filter { $0.sessionName == roomName }
                    guard !panes.isEmpty else {
                        throw APIError.notFound("Room '\(roomName)' not found.")
                    }
                    for pane in panes where coordinator.windowManager.markRoomHandled(paneId: pane.paneId, expectedWorkspacePane: pane.workspaceIdentity) {
                        handledPanes.append(pane.paneId)
                    }
                } else {
                    let target = try await resolvePane(p["pane_id"]?.stringValue, coordinator: coordinator)
                    guard coordinator.windowManager.markRoomHandled(paneId: target.paneId, expectedWorkspacePane: target.identity) else {
                        throw APIError.notFound("The terminal changed. Select the restored terminal and try again.")
                    }
                    handledPanes.append(target.paneId)
                }
                await coordinator.connectedViewerManager?.pushSessionStateToAll()
                await coordinator.broadcastBadgeDecreaseIfNeeded()
                return ["handled_panes": .array(handledPanes.map(JSONValue.string))]

            case "agent.restart":
                try await authorizer.authorize(.operatorStandard, peer: peer)
                let target = try await resolvePane(p["pane_id"]?.stringValue, coordinator: coordinator)
                guard
                    let paneState = coordinator.windowManager.paneStates[target.paneId],
                    let source = AgentForkSource(pane: paneState),
                    let runtimeID = paneState.agentSession?.processRuntimeID, !runtimeID.isEmpty else {
                    throw APIError.notFound("No verified running Agent session found on pane '\(target.paneId)'.")
                }
                let requestID = p["request_id"]?.stringValue.flatMap(UUID.init(uuidString:)) ?? UUID()
                let logout = p["logout"]?.boolValue == true
                let restartRequest = RestartAgentSession(
                    requestID: requestID,
                    source: source,
                    runtimeID: runtimeID,
                    logoutBeforeResume: logout
                )
                try await coordinator.restartAgentSession(restartRequest, expectedWorkspacePane: target.identity)
                return [
                    "pane_id": .string(target.paneId),
                    "request_id": .string(requestID.uuidString),
                    "restarted": .bool(true),
                ]

            case "agent.recover":
                try await authorizer.authorize(.operatorStandard, peer: peer)
                guard let actionRaw = p["action"]?.stringValue else {
                    throw APIError.invalidParams("action is required ('resume' or 'shell').")
                }
                let action: RecoverWorkspacePane.Action
                switch actionRaw {
                case "resume": action = .resume
                case "shell",
                     "useShell": action = .useShell
                default:
                    throw APIError.invalidParams("Unknown recovery action '\(actionRaw)'. Use 'resume' or 'shell'.")
                }
                let target = try await resolvePane(p["pane_id"]?.stringValue, coordinator: coordinator)
                guard let recoveryService = coordinator.workspaceRecovery else {
                    throw APIError.notFound("Workspace recovery is unavailable on this Host.")
                }
                let snapshot = HostRoomStateSnapshot.make(
                    windowManager: coordinator.windowManager,
                    editorManager: coordinator.editorSessionManager,
                    recovery: recoveryService
                )
                guard let recovery = snapshot[target.paneId]?.workspaceRecovery else {
                    throw APIError.notFound("Pane '\(target.paneId)' has no pending workspace recovery.")
                }
                guard recovery.allows(action) else {
                    throw APIError.invalidParams("Recovery action '\(actionRaw)' is not currently allowed for pane '\(target.paneId)'.")
                }
                let request = RecoverWorkspacePane(paneID: target.paneId, recovery: recovery, action: action)
                try await recoveryService.recoverPane(request, expectedPane: target.identity)
                return [
                    "pane_id": .string(target.paneId),
                    "action": .string(action.rawValue),
                    "recovered": .bool(true),
                ]

            case "agent.handoff.retry":
                try await authorizer.authorize(.operatorStandard, peer: peer)
                let target = try await resolvePane(p["pane_id"]?.stringValue, coordinator: coordinator)
                let handoffID: UUID
                if let explicit = p["handoff_id"]?.stringValue {
                    guard let parsed = UUID(uuidString: explicit) else {
                        throw APIError.invalidParams("handoff_id must be a valid UUID.")
                    }
                    handoffID = parsed
                } else if
                    let state = coordinator.windowManager.paneStates[target.paneId],
                    let existing = coordinator.windowManager.handoffStatus(for: state)?.handoffID {
                    handoffID = existing
                } else {
                    throw APIError.notFound("Pane '\(target.paneId)' has no retryable Agent handoff.")
                }
                let requestID = p["request_id"]?.stringValue.flatMap(UUID.init(uuidString:)) ?? UUID()
                let retryReq = RetryAgentHandoffDelivery(requestID: requestID, handoffID: handoffID, paneID: target.paneId)
                let paneID = try await coordinator.retryAgentHandoffDelivery(retryReq, expectedWorkspacePane: target.identity)
                return [
                    "pane_id": .string(paneID),
                    "handoff_id": .string(handoffID.uuidString),
                    "request_id": .string(requestID.uuidString),
                ]

            case "agent.form.list":
                let paneFilter = p["pane_id"]?.stringValue
                var forms: [JSONValue] = []
                for pane in coordinator.windowManager.paneStates.values.sorted(by: { $0.target < $1.target }) {
                    if let paneFilter, pane.paneId != paneFilter {
                        continue
                    }
                    guard let session = pane.agentSession, let open = session.state.openForm else { continue }
                    forms.append(.object(encodeOpenForm(pane: pane, session: session, request: open.request, requestID: open.requestID)))
                }
                return ["forms": .array(forms)]

            case "agent.form.respond":
                guard let requestID = p["request_id"]?.stringValue, !requestID.isEmpty else {
                    throw APIError.invalidParams("request_id is required.")
                }
                let target = try await resolvePane(p["pane_id"]?.stringValue, coordinator: coordinator)
                guard
                    let pane = coordinator.windowManager.paneStates[target.paneId],
                    let session = pane.agentSession,
                    let open = session.state.openForm else {
                    throw APIError.notFound("Pane '\(target.paneId)' has no open response form.")
                }
                let response = try parseAgentResponse(params: p, openRequest: open.request)
                guard
                    AgentResponseSubmissionGuard.shouldDeliver(
                        response: response,
                        openFormRequestID: open.requestID,
                        submittedRequestID: requestID
                    ) else {
                    throw APIError.invalidParams("The open form changed or request_id '\(requestID)' is stale.")
                }
                try await authorizer.authorize(
                    .operatorHumanConfirmed(
                        title: "Submit Agent Form Response?",
                        message: "Allow CtrlX CLI to submit a '\(HostDiagnosticsCLI.openFormKind(open.request))' response (request \(requestID)) on pane \(target.paneId) in room '\(target.info.sessionName)'?"
                    ),
                    peer: peer
                )
                let delivered = await coordinator.deliverPluginResponse(
                    pluginID: session.pluginID,
                    sessionID: target.paneId,
                    requestID: requestID,
                    response: response,
                    expectedWorkspacePane: target.identity
                )
                guard delivered else {
                    throw APIError.notFound("The response could not be delivered (the form or pane may have changed).")
                }
                return [
                    "pane_id": .string(target.paneId),
                    "request_id": .string(requestID),
                    "delivered": .bool(true),
                ]

            default:
                throw APIError.invalidParams("Unsupported agent control method: \(request.method)")
            }
        }

        // MARK: - Helpers

        private static func resolvePane(
            _ explicitPaneID: String?,
            coordinator: AppCoordinator
        ) async throws -> (paneId: String, info: PaneInfo, identity: WorkspacePaneIdentity) {
            let captured = try await AppCoordinator.resolvePaneTarget(explicitPaneID, tmux: coordinator.tmuxService)
            return (captured.info.paneId, captured.info, captured.identity)
        }

        /// Allows either Tier 3A non-Agent operator OR Tier 1 authenticated self-Agent
        /// operating strictly on its own verified pane.
        private static func authorizeSelfOrOperator(
            paneID: String,
            peer: PluginIngressPeer?,
            authorizer: CLICallerAuthorizer,
            coordinator: AppCoordinator
        ) async throws {
            if
                let peer,
                let binding = coordinator.windowManager.currentAgentBinding(forPane: paneID),
                let pid = Int32(binding.processID),
                peer.contains(processID: pid, runtimeID: binding.runtimeID) {
                return
            }
            try await authorizer.authorize(.operatorStandard, peer: peer)
        }

        nonisolated static func encodeRenameFeedback(_ feedback: AgentSessionRenameFeedback) -> [String: JSONValue] {
            var dict: [String: JSONValue] = [
                "outcome": .string(feedback.outcome.rawValue),
                "can_retry": .bool(feedback.canRetry),
            ]
            if let message = feedback.message {
                dict["message"] = .string(message)
            }
            return dict
        }

        static func encodeModelSnapshot(_ snapshot: AgentModelSnapshot, paneID: String) throws -> [String: JSONValue] {
            let modelsJSON: [JSONValue] = snapshot.models.map { option in
                var entry: [String: JSONValue] = [
                    "id": .string(option.id),
                    "name": .string(option.name),
                    "efforts": .array(option.efforts.map(JSONValue.string)),
                ]
                if let defaultEffort = option.defaultEffort {
                    entry["default_effort"] = .string(defaultEffort)
                }
                if let contextTokens = option.contextWindowTokens {
                    entry["context_window_tokens"] = .int(contextTokens)
                }
                return .object(entry)
            }
            var result: [String: JSONValue] = [
                "pane_id": .string(paneID),
                "runtime_id": .string(snapshot.runtimeID),
                "models": .array(modelsJSON),
            ]
            if let selection = snapshot.selection {
                var sel: [String: JSONValue] = ["model": .string(selection.model)]
                if let effort = selection.effort {
                    sel["effort"] = .string(effort)
                }
                result["selection"] = .object(sel)
            } else {
                result["selection"] = .null
            }
            result["conversation_id"] = snapshot.conversationID.map(JSONValue.string) ?? .null
            result["control_transport"] = snapshot.controlTransport.map { .string($0.rawValue) } ?? .null
            result["allows_switch_while_working"] = snapshot.allowsSwitchWhileWorking.map(JSONValue.bool) ?? .null
            result["unavailable_reason"] = snapshot.unavailableReason.map(JSONValue.string) ?? .null
            result["catalog_warning"] = snapshot.catalogWarning.map(JSONValue.string) ?? .null
            return result
        }

        private static func encodeInspect(
            paneID: String,
            paneInfo: PaneInfo,
            identity: WorkspacePaneIdentity,
            state: PaneState?,
            coordinator: AppCoordinator
        ) throws -> [String: JSONValue] {
            let openForm: JSONValue = if let state, let session = state.agentSession, let open = session.state.openForm {
                .object(encodeOpenForm(pane: state, session: session, request: open.request, requestID: open.requestID))
            } else {
                .null
            }
            let handoffJSON: JSONValue = if let state, let handoff = coordinator.windowManager.handoffStatus(for: state) {
                .object([
                    "handoff_id": .string(handoff.handoffID.uuidString),
                    "source_plugin_id": .string(handoff.sourcePluginID),
                    "target_plugin_id": .string(handoff.targetPluginID),
                    "status": .string(handoff.status.rawValue),
                    "message": handoff.message.map(JSONValue.string) ?? .null,
                    "can_retry": .bool(handoff.canRetry),
                ])
            } else {
                .null
            }
            let recoveryJSON: JSONValue = if let recovery = state?.workspaceRecovery {
                .object([
                    "attempt_id": .string(recovery.attemptID.uuidString),
                    "reason": .string(recovery.reason),
                    "can_resume": .bool(recovery.canResume),
                    "can_use_shell": .bool(recovery.canUseShell),
                    "can_retry": .bool(recovery.canRetry),
                    "blocks_input": .bool(recovery.blocksInput),
                    "is_ready": .bool(recovery.isReady),
                ])
            } else {
                .null
            }
            let workflowStatus = state?.workflow ?? state.flatMap { coordinator.windowManager.workflowStatus(for: $0) }
            let workflowJSON: JSONValue = if let wf = workflowStatus {
                .object([
                    "host_id": .string(wf.hostID.uuidString),
                    "run_id": .string(wf.runID.uuidString),
                    "name": .string(wf.name),
                    "status": .string(wf.status.rawValue),
                    "round": .int(wf.round),
                    "node_name": wf.nodeName.map(JSONValue.string) ?? .null,
                    "issue": wf.issue.map(JSONValue.string) ?? .null,
                    "verifying": .bool(wf.verifying),
                    "needs_attention": .bool(wf.needsAttention),
                    "awaiting_step_completion": .bool(wf.awaitingStepCompletion == true),
                    "stalled": .bool(wf.stalled == true),
                    "waiting_for_background_work": .bool(wf.waitingForBackgroundWork == true),
                    "can_continue_interrupted_step": .bool(wf.canContinueInterruptedStep == true),
                    "blocks_input": .bool(!wf.status.isTerminal),
                ])
            } else {
                .null
            }
            let shortcutPrefs = coordinator.agentModelPreferences.preferences(
                for: .init(hostID: "local", windowID: state?.workspaceIdentity?.windowID ?? identity.windowID)
            )
            let shortcutsJSON: JSONValue = .object([
                "hidden_models": .array(shortcutPrefs.hidden.models.sorted().map(JSONValue.string)),
                "hidden_efforts": .array(shortcutPrefs.hidden.efforts.sorted().map(JSONValue.string)),
                "revision": shortcutPrefs.revision.map { .int(Int($0)) } ?? .null,
            ])
            let liveTarget = coordinator.windowManager.liveAgentControlTarget(forPane: paneID) ?? state?.agentControlTarget
            let accountIdentity = coordinator.resolvePaneAccountIdentity(paneID: paneID)
            return [
                "pane_id": .string(paneID),
                "room": .string(paneInfo.sessionName),
                "window_id": .string(paneInfo.windowId),
                "window_name": .string(paneInfo.windowName),
                "cwd": .string(paneInfo.currentPath),
                "command": .string(paneInfo.command),
                "has_agent_session": .bool(state?.agentSession != nil),
                "plugin_id": state?.agentSession.map { .string($0.pluginID) } ?? .null,
                "provider_id": accountIdentity.providerID.map(JSONValue.string) ?? .null,
                "account_alias": accountIdentity.accountAlias.map(JSONValue.string) ?? .null,
                "agent_state": APIPaneInfo.cliStateName(for: state?.agentSession).map(JSONValue.string) ?? .null,
                "runtime_id": state?.agentSession?.processRuntimeID.map(JSONValue.string) ?? .null,
                "claude_session_id": state?.claudeSessionID.map(JSONValue.string) ?? .null,
                "effective_conversation_id": state?.effectiveControlConversationID.map(JSONValue.string) ?? .null,
                "control_target": liveTarget.map(APIPaneInfo.encodeControlTarget) ?? .null,
                "yolo_mode": .bool(state?.yoloMode ?? false),
                "permission_mode": state?.permissionMode.map(JSONValue.string) ?? .null,
                "open_form": openForm,
                "workflow": workflowJSON,
                "model_shortcuts": shortcutsJSON,
                "handoff": handoffJSON,
                "recovery": recoveryJSON,
            ]
        }

        private static func encodeOpenForm(
            pane: PaneState,
            session: AgentSession,
            request: AgentResponseRequest,
            requestID: String
        ) -> [String: JSONValue] {
            var dict: [String: JSONValue] = [
                "pane_id": .string(pane.paneId),
                "room": .string(pane.sessionName),
                "plugin_id": .string(session.pluginID),
                "request_id": .string(requestID),
                "kind": .string(HostDiagnosticsCLI.openFormKind(request)),
                "is_blocking": .bool(request.isBlocking),
            ]
            switch request {
            case let .permission(perm):
                dict["title"] = .string(perm.title)
                dict["description"] = .string(perm.description)
                dict["is_auto_approvable"] = .bool(perm.isAutoApprovable)
                dict["allows_custom_instructions"] = .bool(perm.allowsCustomInstructions)
                dict["suggestions"] = .array(perm.suggestions.map { s in
                    .object(["id": .string(s.id), "label": .string(s.label), "detail": s.detail.map(JSONValue.string) ?? .null])
                })
            case let .approvePlan(plan):
                dict["title"] = .string(plan.title)
                dict["allows_edit"] = .bool(plan.allowsEdit)
                dict["plan_preview"] = .string(String(plan.plan.prefix(4_096)))
            case let .askUserQuestion(ask):
                dict["questions"] = .array(ask.questions.map { q in
                    .object([
                        "id": .string(q.id),
                        "header": .string(q.header),
                        "question": .string(q.question),
                        "multi_select": .bool(q.multiSelect),
                        "allows_free_text": .bool(q.allowsFreeText),
                        "options": .array(q.options.map { opt in
                            .object(["id": .string(opt.id), "label": .string(opt.label), "description": .string(opt.description)])
                        }),
                    ])
                })
            case let .prompt(prompt):
                dict["title"] = .string(prompt.title)
            case let .replyAfterStop(reply):
                dict["title"] = .string(reply.title)
                if let summary = reply.summary {
                    dict["summary"] = .string(summary)
                }
            }
            return dict
        }

        static func parseAgentResponse(
            params p: [String: JSONValue],
            openRequest: AgentResponseRequest
        ) throws -> AgentResponse {
            switch openRequest {
            case .permission:
                let decisionRaw = p["decision"]?.stringValue ?? ""
                let suggestion = p["suggestion_id"]?.stringValue
                switch decisionRaw {
                case "allow":
                    return .permission(decision: .allow, appliedSuggestionID: suggestion)
                case "deny":
                    if let feedback = p["text"]?.stringValue, !feedback.isEmpty {
                        return .permission(decision: .denyWithFeedback(feedback), appliedSuggestionID: suggestion)
                    }
                    return .permission(decision: .deny, appliedSuggestionID: suggestion)
                default:
                    throw APIError.invalidParams("Permission form requires decision 'allow' or 'deny'.")
                }
            case .approvePlan:
                let decisionRaw = p["decision"]?.stringValue ?? ""
                let edited = p["text"]?.stringValue
                switch decisionRaw {
                case "approve",
                     "allow":
                    return .approvePlan(decision: .approve, editedPlan: edited)
                case "reject",
                     "deny":
                    return .approvePlan(decision: .reject, editedPlan: edited)
                default:
                    throw APIError.invalidParams("Plan approval form requires decision 'approve' or 'reject'.")
                }
            case let .askUserQuestion(ask):
                if let rawAnswers = p["answers"] {
                    let answers = try rawAnswers.decode([QuestionAnswer].self)
                    return .askUserQuestion(answers: answers)
                }
                guard let firstQuestion = ask.questions.first else {
                    throw APIError.invalidParams("Question form has no questions.")
                }
                let selected = arrayOfStrings(p["choices"]) ?? []
                let freeText = p["text"]?.stringValue
                guard !selected.isEmpty || (freeText?.isEmpty == false) else {
                    throw APIError.invalidParams("Question form requires 'choices', 'text', or structured 'answers'.")
                }
                return .askUserQuestion(answers: [
                    QuestionAnswer(questionID: firstQuestion.id, selectedOptionIDs: selected, freeText: freeText),
                ])
            case .prompt:
                guard let text = p["text"]?.stringValue else {
                    throw APIError.invalidParams("Prompt form requires 'text'.")
                }
                return .prompt(text: text)
            case .replyAfterStop:
                return .replyAfterStop(text: p["text"]?.stringValue ?? "")
            }
        }

        private static func arrayOfStrings(_ value: JSONValue?) -> [String]? {
            guard case let .array(items) = value else { return nil }
            return items.compactMap(\.stringValue)
        }
    }

    extension AppCoordinator {
        func makeCLICallerAuthorizer() -> CLICallerAuthorizer {
            @Dependency(PreferencesService.self) var preferences
            return CLICallerAuthorizer(
                isOperatorCLIEnabled: {
                    preferences.optionalBool(CLICallerAuthorizer.operatorCLIEnabledPreferenceKey) ?? true
                },
                managedAgents: { [weak self] in
                    await MainActor.run {
                        guard let self else { return ManagedAgentProcessSnapshot(agents: []) }
                        var agents: [ManagedAgentProcessSnapshot.AgentProcess] = []
                        var agentPaneShellPIDs: Set<Int32> = []
                        for (paneID, pane) in self.windowManager.paneStates where pane.agentSession != nil {
                            if
                                let binding = self.windowManager.currentAgentBinding(forPane: paneID),
                                let pid = Int32(binding.processID) {
                                agents.append(.init(processID: pid, runtimeID: binding.runtimeID))
                            }
                        }
                        if
                            let cachedLiveness = self.tmuxService.cachedAgentPaneShellPIDs(for: Set(
                                self.windowManager.paneStates.values.compactMap { $0.agentSession != nil ? $0.paneId : nil }
                            )) {
                            agentPaneShellPIDs.formUnion(cachedLiveness)
                        }
                        return ManagedAgentProcessSnapshot(
                            agents: agents,
                            agentPaneShellPIDs: agentPaneShellPIDs,
                            managedBuildProcesses: self.swiftBuildQueue.activeBuildProcessesSnapshot(),
                            managedBuildRegistryError: self.swiftBuildQueue.persistedBuildProcessRecoveryError()
                        )
                    }
                }
            )
        }

        nonisolated static func parseWorktreeParam(_ value: JSONValue?) throws -> ForkAgentSession.Worktree? {
            guard let value, value != .null else { return nil }
            guard
                case let .object(dict) = value,
                let name = dict["name"]?.stringValue, !name.isEmpty,
                let expectedHead = (dict["expected_head"] ?? dict["expectedHead"])?.stringValue, !expectedHead.isEmpty else {
                throw APIError.invalidParams("worktree requires non-empty 'name' and 'expected_head'.")
            }
            let allowUncommitted = (dict["allow_uncommitted"] ?? dict["allowUncommittedChanges"])?.boolValue ?? false
            return ForkAgentSession.Worktree(
                name: name,
                expectedHead: expectedHead,
                allowUncommittedChanges: allowUncommitted
            )
        }

        func makeAPIPaneInfo(pane: PaneInfo) -> APIPaneInfo {
            let state = windowManager.paneStates[pane.paneId]
            let accountIdentity = resolvePaneAccountIdentity(paneID: pane.paneId)
            return APIPaneInfo(
                id: pane.paneId,
                index: pane.paneIndex,
                isActive: pane.isActive,
                command: pane.command,
                cwd: pane.currentPath,
                width: pane.width,
                height: pane.height,
                windowId: pane.windowId,
                hasAgentSession: state?.agentSession != nil,
                pluginID: state?.agentSession?.pluginID,
                agentState: APIPaneInfo.cliStateName(for: state?.agentSession),
                conversationID: state?.effectiveControlConversationID,
                controlTarget: state?.agentControlTarget,
                yoloMode: state?.agentSession != nil ? state?.yoloMode : nil,
                permissionMode: state?.permissionMode,
                hasOpenForm: state?.agentSession?.state.openForm != nil,
                progress: state?.progress,
                providerID: accountIdentity.providerID,
                accountAlias: accountIdentity.accountAlias
            )
        }
    }
#endif
