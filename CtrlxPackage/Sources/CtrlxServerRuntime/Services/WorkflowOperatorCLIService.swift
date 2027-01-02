#if os(macOS)
    import CtrlxServerCore
    import CtrlxServerWorkflows
    import CryptoKit
    import CtrlxCore
    import CtrlxNetworking
    import CtrlxPluginProtocol
    import Dependencies
    import Foundation

    /// Structured error returned when `AgentWorkflowService` rejects a start request
    /// (e.g. participating Agents already belong to an unfinished workflow).
    package struct WorkflowStartRejectedError: Error, Sendable {
        package let rejection: AgentWorkflowStartRejection

        package var message: String {
            guard !rejection.conflicts.isEmpty else {
                return rejection.message
            }
            let details = rejection.conflicts.map { conflict in
                let agents = conflict.agentNames.joined(separator: ", ")
                return "\(conflict.run.name) (\(conflict.run.id.uuidString)): \(agents)"
            }.joined(separator: "; ")
            return "\(rejection.message) Conflicts: \(details)"
        }
    }

    /// Operator-facing Workflow CLI methods (Tier 0 read, Tier 3A operator mutation,
    /// Tier 3B human-confirmed approval). Complements — never relaxes — Tier 1
    /// participant commands (`workflow.finish/completeStep/exitLoop/attachments/status`)
    /// and Tier 2 Orbie commands.
    @MainActor
    package enum WorkflowOperatorCLIService {
        package nonisolated static let methods: [String] = [
            "workflow.launch_catalog",
            "workflow.list",
            "workflow.show",
            "workflow.runs",
            "workflow.run",
            "workflow.invocations",
            "workflow.text",
            "workflow.approvals",
            "workflow.background_result",
            "workflow.validate",
            "workflow.save",
            "workflow.delete",
            "workflow.start",
            "workflow.pause",
            "workflow.resume",
            "workflow.renew",
            "workflow.remind",
            "workflow.end",
            "workflow.delete_run",
            "workflow.accept_background",
            "workflow.decide_approval",
            "workflow.attachment.upload",
            "workflow.attachment.discard",
        ]

        package static func handle(
            _ request: JSONRPCRequest,
            peer: PluginIngressPeer?,
            coordinator: AppCoordinator
        ) async -> JSONRPCResponse {
            await handle(
                request,
                peer: peer,
                authorizer: coordinator.makeCLICallerAuthorizer(),
                hostLabel: nil,
                resolveHostID: {
                    @Dependency(HostIdentityClient.self) var identityClient
                    return try await identityClient.load()
                },
                perform: { command, operatorName in
                    try await coordinator.handleAgentWorkflowRequest(command, operatorName: operatorName)
                }
            )
        }

        package static func handle(
            _ request: JSONRPCRequest,
            peer: PluginIngressPeer?,
            authorizer: CLICallerAuthorizer,
            hostLabel: String?,
            resolveHostID: @escaping @MainActor () async throws -> UUID,
            perform: @escaping @MainActor (ManageAgentWorkflows, String) async throws -> AgentWorkflowResponse,
            supportsStartAttachmentMerge: Bool = true,
            supportsStartNotifyOverride: Bool = true,
            supportsDirectoryGuard: Bool = true,
            supportsRoomWorkflows: Bool = true,
            supportsWorkflowEnhancements: Bool = true,
            supportsWorkflowAcceptance: Bool = true,
            supportsRequiredStartRoomID: Bool = true,
            supportsPresetMaxRounds: Bool = true,
            remoteHomeDirectory: String? = nil,
            openAttachmentStream: @escaping (String, Int) throws -> FilesCLIService.UploadStream = FilesCLIService.openRegularUploadStream
        ) async -> JSONRPCResponse {
            do {
                let result = try await execute(
                    request,
                    peer: peer,
                    authorizer: authorizer,
                    hostLabel: hostLabel,
                    resolveHostID: resolveHostID,
                    perform: perform,
                    supportsStartAttachmentMerge: supportsStartAttachmentMerge,
                    supportsStartNotifyOverride: supportsStartNotifyOverride,
                    supportsDirectoryGuard: supportsDirectoryGuard,
                    supportsRoomWorkflows: supportsRoomWorkflows,
                    supportsWorkflowEnhancements: supportsWorkflowEnhancements,
                    supportsWorkflowAcceptance: supportsWorkflowAcceptance,
                    supportsRequiredStartRoomID: supportsRequiredStartRoomID,
                    supportsPresetMaxRounds: supportsPresetMaxRounds,
                    remoteHomeDirectory: remoteHomeDirectory,
                    openAttachmentStream: openAttachmentStream
                )
                return .init(id: request.id, result: result)
            } catch let error as CLICallerAuthorizationError {
                return .init(id: request.id, error: .init(code: error.code, message: error.message))
            } catch let error as CLIRemoteHostBridge.BridgeError {
                return .init(id: request.id, error: .init(code: error.code, message: error.message))
            } catch let error as WorkflowStartRejectedError {
                return .init(id: request.id, error: .init(code: "workflow_start_rejected", message: error.message))
            } catch let error as APIError {
                let code = switch error {
                case .notFound: "not_found"
                case .invalidParams: "invalid_params"
                }
                return .init(id: request.id, error: .init(code: code, message: error.localizedDescription))
            } catch {
                return .init(id: request.id, error: .init(code: "workflow_failed", message: error.localizedDescription))
            }
        }

        private static func execute(
            _ request: JSONRPCRequest,
            peer: PluginIngressPeer?,
            authorizer: CLICallerAuthorizer,
            hostLabel: String?,
            resolveHostID: @escaping @MainActor () async throws -> UUID,
            perform: @escaping @MainActor (ManageAgentWorkflows, String) async throws -> AgentWorkflowResponse,
            supportsStartAttachmentMerge: Bool,
            supportsStartNotifyOverride: Bool,
            supportsDirectoryGuard: Bool,
            supportsRoomWorkflows: Bool,
            supportsWorkflowEnhancements: Bool,
            supportsWorkflowAcceptance: Bool,
            supportsRequiredStartRoomID: Bool,
            supportsPresetMaxRounds: Bool,
            remoteHomeDirectory: String?,
            openAttachmentStream: (String, Int) throws -> FilesCLIService.UploadStream
        ) async throws -> [String: JSONValue] {
            let p = request.params
            let roomVersion: Int? = supportsRoomWorkflows ? AgentWorkflowWire.roomWorkflowVersion : nil
            let enhancementsVersion: Int? = supportsWorkflowEnhancements ? AgentWorkflowWire.enhancementsVersion : nil
            let acceptanceVersion: Int? = supportsWorkflowAcceptance ? AgentWorkflowWire.acceptanceVersion : nil

            func send(
                _ operation: ManageAgentWorkflows.Operation,
                expectedHostID: UUID? = nil,
                operatorName: String = "CLI"
            ) async throws -> AgentWorkflowResponse {
                try await perform(
                    ManageAgentWorkflows(
                        operation,
                        expectedHostID: expectedHostID,
                        roomWorkflowVersion: roomVersion,
                        workflowEnhancementsVersion: enhancementsVersion,
                        workflowAcceptanceVersion: acceptanceVersion
                    ),
                    operatorName
                )
            }

            func parsePresetOptions(for definitionID: UUID? = nil) throws -> AgentWorkflowPresetOptions? {
                let topLevelKeys = ["commit", "acceptance", "publish", "requires_artifacts", "max_rounds"]
                let hasTopLevelFlags = topLevelKeys.contains { p[$0] != nil && p[$0] != .null }
                let rawOptions: AgentWorkflowPresetOptions?
                if let rawPresetOptions = p["preset_options"], rawPresetOptions != .null {
                    if hasTopLevelFlags {
                        throw APIError.invalidParams(
                            "Specify either preset_options or top-level preset option flags (commit, acceptance, publish, requires_artifacts, max_rounds), not both."
                        )
                    }
                    guard case let .object(dict) = rawPresetOptions else {
                        throw APIError.invalidParams("preset_options must be a JSON object.")
                    }
                    let allowedKeys: Set<String> = ["commit", "acceptance", "publish", "requiresArtifacts", "maximumRounds"]
                    let unknownKeys = Set(dict.keys).subtracting(allowedKeys)
                    guard unknownKeys.isEmpty else {
                        throw APIError.invalidParams("Unknown preset_options key(s): \(unknownKeys.sorted().joined(separator: ", ")).")
                    }
                    let decoded = try rawPresetOptions.decode(AgentWorkflowPresetOptions.self)
                    rawOptions = decoded.isEmpty ? nil : decoded
                } else {
                    let commitOpt: Bool? = if let raw = p["commit"], raw != .null {
                        try {
                            guard let v = raw.boolValue else { throw APIError.invalidParams("commit must be a boolean.") }
                            return v
                        }()
                    } else { nil }
                    let acceptanceOpt: Bool? = if let raw = p["acceptance"], raw != .null {
                        try {
                            guard let v = raw.boolValue else { throw APIError.invalidParams("acceptance must be a boolean.") }
                            return v
                        }()
                    } else { nil }
                    let publishOpt: Bool? = if let raw = p["publish"], raw != .null {
                        try {
                            guard let v = raw.boolValue else { throw APIError.invalidParams("publish must be a boolean.") }
                            return v
                        }()
                    } else { nil }
                    let artifactsOpt: Bool? = if let raw = p["requires_artifacts"], raw != .null {
                        try {
                            guard let v = raw.boolValue else { throw APIError.invalidParams("requires_artifacts must be a boolean.") }
                            return v
                        }()
                    } else { nil }
                    let maxRoundsOpt: Int? = if let raw = p["max_rounds"], raw != .null {
                        try {
                            guard let v = raw.intValue else { throw APIError.invalidParams("max_rounds must be an integer.") }
                            return v
                        }()
                    } else { nil }
                    let built = AgentWorkflowPresetOptions(
                        commit: commitOpt,
                        acceptance: acceptanceOpt,
                        publish: publishOpt,
                        requiresArtifacts: artifactsOpt,
                        maximumRounds: maxRoundsOpt
                    )
                    rawOptions = built.isEmpty ? nil : built
                }
                guard let rawOptions else { return nil }
                if let definitionID, let scenario = AgentWorkflowScenario.builtIn(id: definitionID) {
                    return try rawOptions.normalizedOrNil(for: scenario)
                }
                return rawOptions.isEmpty ? nil : rawOptions
            }

            func expectedMutationHostID() async throws -> UUID {
                if let explicit = try optionalUUID(p, "expected_host_id") {
                    return explicit
                }
                return try await resolveHostID()
            }

            switch request.method {
            case "workflow.launch_catalog":
                let pluginID = p["plugin_id"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
                let providerID = p["provider_id"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
                guard p["working_directory"] == nil || p["working_directory"]?.stringValue != nil else {
                    throw APIError.invalidParams("working_directory must be a string.")
                }
                let workingDirectory = p["working_directory"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
                let refresh = p["refresh"]?.boolValue ?? false
                if let pluginID, pluginID.isEmpty {
                    throw APIError.invalidParams("plugin_id must be nonempty.")
                }
                if let providerID, providerID.isEmpty || pluginID == nil {
                    throw APIError.invalidParams("Specify plugin_id alongside a nonempty provider_id.")
                }
                if let workingDirectory, workingDirectory.isEmpty {
                    throw APIError.invalidParams("working_directory must be nonempty.")
                }
                let response = try await send(
                    .launchCatalog(pluginID: pluginID, providerID: providerID, refresh: refresh, workingDirectory: workingDirectory)
                )
                return try encodeResponse(response)

            case "workflow.list":
                let offset = p["offset"]?.intValue ?? 0
                let limit = p["limit"]?.intValue
                let query = p["query"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
                let tag = p["tag"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
                guard offset >= 0 else {
                    throw APIError.invalidParams("offset must be >= 0.")
                }
                if let limit, limit < 1 {
                    throw APIError.invalidParams("limit must be >= 1.")
                }
                let hasFilter = (query?.isEmpty == false) || (tag?.isEmpty == false) || limit != nil
                if !hasFilter {
                    let response = try await send(.definitions(offset: offset))
                    return try encodeResponse(response)
                }
                let (allDefs, hostID) = try await fetchAllDefinitions(
                    perform: perform,
                    roomWorkflowVersion: roomVersion,
                    workflowEnhancementsVersion: enhancementsVersion
                )
                let filtered = allDefs.filter { def in
                    let matchesQuery: Bool = if let query, !query.isEmpty {
                        def.name.localizedStandardContains(query)
                            || (def.scenarioID?.localizedStandardContains(query) == true)
                            || (def.tags?.contains { $0.localizedStandardContains(query) } == true)
                    } else {
                        true
                    }
                    let matchesTag: Bool = if let tag, !tag.isEmpty {
                        def.tags?.contains { $0.caseInsensitiveCompare(tag) == .orderedSame } == true
                    } else {
                        true
                    }
                    return matchesQuery && matchesTag
                }
                let pageStart = min(offset, filtered.count)
                let effectiveLimit = limit ?? filtered.count
                let pageEnd = min(pageStart + effectiveLimit, filtered.count)
                let pageItems = Array(filtered[pageStart..<pageEnd])
                let nextOffset: Int? = pageEnd < filtered.count ? pageEnd : nil
                var response = AgentWorkflowResponse(hostID: hostID)
                response.definitions = AgentWorkflowPage(items: pageItems, nextOffset: nextOffset)
                return try encodeResponse(response)

            case "workflow.show":
                let id = try requireUUID(p, "id")
                let presetOptions = try parsePresetOptions(for: id)
                if presetOptions?.acceptance == true, !supportsWorkflowAcceptance {
                    let target = hostLabel ?? "remote Host"
                    throw CLIRemoteHostBridge.BridgeError(
                        code: "unsupported_on_remote_host",
                        message: "Workflow acceptance testing is not supported by '\(target)'. Update CtrlX on that Mac."
                    )
                }
                if presetOptions?.maximumRounds != nil, !supportsPresetMaxRounds {
                    let target = hostLabel ?? "remote Host"
                    throw CLIRemoteHostBridge.BridgeError(
                        code: "unsupported_on_remote_host",
                        message: "Custom --max-rounds for built-in workflows is not supported by '\(target)'. Update CtrlX on that Mac."
                    )
                }
                if presetOptions != nil, !supportsWorkflowEnhancements {
                    let target = hostLabel ?? "remote Host"
                    throw CLIRemoteHostBridge.BridgeError(
                        code: "unsupported_on_remote_host",
                        message: "Built-in workflow preset options are not supported by '\(target)'. Update CtrlX on that Mac."
                    )
                }
                var response = try await send(.definition(id))
                if let presetOptions, let saved = response.definition {
                    guard saved.isReadOnlyBuiltIn, let scenario = saved.builtInScenario else {
                        throw APIError.invalidParams("Preset options are only supported for built-in workflow presets.")
                    }
                    if presetOptions.acceptance == true, saved.revision < 9 {
                        let target = hostLabel ?? "remote Host"
                        throw CLIRemoteHostBridge.BridgeError(
                            code: "unsupported_on_remote_host",
                            message: "Workflow acceptance testing is not supported by '\(target)'. Update CtrlX on that Mac."
                        )
                    }
                    var expanded = try scenario.builtInDefinition(hostID: saved.hostID, options: presetOptions)
                    expanded.revision = saved.revision
                    response.definition = expanded
                }
                return try encodeResponse(response)

            case "workflow.runs":
                let offset = p["offset"]?.intValue ?? 0
                let limit = p["limit"]?.intValue
                let defFilter = try optionalUUID(p, "definition_id")
                let roomFilter = try optionalUUID(p, "room_id")
                guard offset >= 0 else {
                    throw APIError.invalidParams("offset must be >= 0.")
                }
                if let limit, limit < 1 {
                    throw APIError.invalidParams("limit must be >= 1.")
                }
                if defFilter == nil && roomFilter == nil && limit == nil {
                    let response = try await send(.runs(offset: offset))
                    return try encodeResponse(response)
                }
                let (allRuns, hostID) = try await fetchAllRuns(
                    perform: perform,
                    roomWorkflowVersion: roomVersion,
                    workflowEnhancementsVersion: enhancementsVersion
                )
                let filtered = allRuns.filter { run in
                    let matchesDef = defFilter == nil || run.definitionID == defFilter
                    let matchesRoom = roomFilter == nil || run.roomID == roomFilter
                    return matchesDef && matchesRoom
                }
                let pageStart = min(offset, filtered.count)
                let effectiveLimit = limit ?? filtered.count
                let pageEnd = min(pageStart + effectiveLimit, filtered.count)
                let pageItems = Array(filtered[pageStart..<pageEnd])
                let nextOffset: Int? = pageEnd < filtered.count ? pageEnd : nil
                var response = AgentWorkflowResponse(hostID: hostID)
                response.runs = AgentWorkflowPage(items: pageItems, nextOffset: nextOffset)
                return try encodeResponse(response)

            case "workflow.run":
                let id = try requireUUID(p, "id")
                let response = try await send(.run(id))
                return try encodeResponse(response)

            case "workflow.invocations":
                let runID = try requireUUID(p, "run_id")
                let offset = p["offset"]?.intValue ?? 0
                let response = try await send(.invocations(runID: runID, offset: offset))
                return try encodeResponse(response)

            case "workflow.text":
                let runID = try requireUUID(p, "run_id")
                let invocationID = try requireUUID(p, "invocation_id")
                let partRaw = p["part"]?.stringValue ?? "result"
                guard let part = ManageAgentWorkflows.TextPart(rawValue: partRaw) else {
                    throw APIError.invalidParams("part must be 'input' or 'result'.")
                }
                let offset = p["offset"]?.intValue ?? 0
                let response = try await send(.text(runID: runID, invocationID: invocationID, part: part, offset: offset))
                return try encodeResponse(response)

            case "workflow.approvals":
                var pending: [JSONValue] = []
                if let runFilter = try optionalUUID(p, "run_id") {
                    let runResp = try await send(.run(runFilter))
                    if let state = runResp.run, let approvalID = state.summary.pendingApprovalID {
                        let proposal = try? await send(
                            .text(runID: state.summary.id, invocationID: approvalID, part: .input, offset: 0)
                        ).text?.text
                        pending.append(.object(buildApprovalRecord(state: state, invocationID: approvalID, proposalText: proposal)))
                    }
                } else {
                    let (allRuns, _) = try await fetchAllRuns(
                        perform: perform,
                        roomWorkflowVersion: roomVersion,
                        workflowEnhancementsVersion: enhancementsVersion
                    )
                    for run in allRuns {
                        guard let approvalID = run.pendingApprovalID else { continue }
                        let runResp = try await send(.run(run.id))
                        guard let state = runResp.run else { continue }
                        let proposal = try? await send(
                            .text(runID: run.id, invocationID: approvalID, part: .input, offset: 0)
                        ).text?.text
                        pending.append(.object(buildApprovalRecord(state: state, invocationID: approvalID, proposalText: proposal)))
                    }
                }
                return ["approvals": .array(pending)]

            case "workflow.background_result":
                let runID = try requireUUID(p, "run_id")
                let invocationID: UUID
                if let explicit = try optionalUUID(p, "invocation_id") {
                    invocationID = explicit
                } else {
                    let runResp = try await send(.run(runID))
                    let candidates = runResp.backgroundResultInvocationIDs ?? []
                    guard candidates.count == 1, let only = candidates.first else {
                        if candidates.isEmpty {
                            throw APIError.notFound("Workflow run \(runID.uuidString) has no pending background result.")
                        }
                        throw APIError.invalidParams("Workflow run \(runID.uuidString) has \(candidates.count) background results; specify an invocation UUID.")
                    }
                    invocationID = only
                }
                let offset = p["offset"]?.intValue ?? 0
                let response = try await send(.backgroundResult(runID: runID, invocationID: invocationID, offset: offset))
                return try encodeResponse(response)

            case "workflow.validate":
                guard let defValue = p["definition"] else {
                    throw APIError.invalidParams("definition JSON object is required.")
                }
                let decoded = try defValue.decode(AgentWorkflowDefinition.self)
                let (definition, _) = decoded.normalizingWorkingDirectoryForSave()
                guard !AgentWorkflowScenario.isBuiltInDefinitionID(definition.id), definition.isBuiltIn != true else {
                    throw APIError.invalidParams("Built-in workflow configurations are read-only. Duplicate or create a new configuration with a fresh UUID.")
                }
                try AgentWorkflowWire.validate(definition)
                return try ["valid": .bool(true), "definition": JSONValue(encoding: AgentWorkflowDefinitionSummary(definition))]

            case "workflow.save":
                try await authorizer.authorize(.operatorStandard, peer: peer)
                guard let defValue = p["definition"] else {
                    throw APIError.invalidParams("definition JSON object is required.")
                }
                let decoded = try defValue.decode(AgentWorkflowDefinition.self)
                let (definition, clearedByBlank) = decoded.normalizingWorkingDirectoryForSave()
                let explicitClearFlag: Bool?
                if let rawClear = p["clear_working_directory"], rawClear != .null {
                    guard let value = rawClear.boolValue else {
                        throw APIError.invalidParams("clear_working_directory must be a boolean.")
                    }
                    explicitClearFlag = value
                } else {
                    explicitClearFlag = nil
                }
                if explicitClearFlag == true, definition.workingDirectory != nil {
                    throw APIError.invalidParams("Cannot both set workingDirectory and clear_working_directory.")
                }
                let explicitNullInJSON = if case let .object(defObj) = defValue, defObj["workingDirectory"] == .null {
                    true
                } else {
                    false
                }
                let clearWorkingDirectory: Bool? = (explicitClearFlag == true || explicitNullInJSON || clearedByBlank) ? true : nil
                if !supportsDirectoryGuard, definition.workingDirectory != nil || clearWorkingDirectory == true || explicitClearFlag != nil {
                    let target = hostLabel ?? "remote Host"
                    throw CLIRemoteHostBridge.BridgeError(
                        code: "unsupported_on_remote_host",
                        message: "Workflow target workingDirectory is not supported by '\(target)'. Update CtrlX on that Mac."
                    )
                }
                if !supportsWorkflowEnhancements,
                   definition.agentLaunchSpecs?.values.contains(where: \.usesEnhancementsFeature) == true {
                    let target = hostLabel ?? "remote Host"
                    throw CLIRemoteHostBridge.BridgeError(
                        code: "unsupported_on_remote_host",
                        message: "Workflow auto-create Fork and auto-recycle are not supported by '\(target)'. Update CtrlX on that Mac."
                    )
                }
                let expectedRevision = p["revision"]?.intValue
                // Defer full validation to Host when updating without an explicit target
                // directory so the Host can merge an existing workingDirectory first (D1).
                if expectedRevision == nil || definition.workingDirectory != nil || clearWorkingDirectory == true {
                    try AgentWorkflowWire.validate(definition)
                }
                let hostID = try await expectedMutationHostID()
                let response = try await send(
                    .save(definition, expectedRevision: expectedRevision, clearWorkingDirectory: clearWorkingDirectory),
                    expectedHostID: hostID
                )
                return try encodeResponse(response)

            case "workflow.delete":
                try await authorizer.authorize(.operatorStandard, peer: peer)
                let id = try requireUUID(p, "id")
                guard let revision = p["revision"]?.intValue, revision >= 1 else {
                    throw APIError.invalidParams("revision >= 1 is required.")
                }
                let hostID = try await expectedMutationHostID()
                let response = try await send(.deleteDefinition(id, expectedRevision: revision), expectedHostID: hostID)
                return try encodeResponse(response)

            case "workflow.start":
                try await authorizer.authorize(.operatorStandard, peer: peer)
                let id = try requireUUID(p, "id")
                guard let revision = p["revision"]?.intValue, revision >= 1 else {
                    throw APIError.invalidParams("revision >= 1 is required.")
                }
                let requestID = try requireUUID(p, "request_id")
                guard
                    let expiresRaw = p["expires_at"]?.stringValue,
                    let expiresAt = ISO8601DateFormatter().date(from: expiresRaw) else {
                    throw APIError.invalidParams("expires_at must be an ISO-8601 timestamp.")
                }
                let notifyOnCompletion: Bool?
                if let rawNotify = p["notify"], rawNotify != .null {
                    guard let value = rawNotify.boolValue else {
                        throw APIError.invalidParams("notify must be a boolean.")
                    }
                    guard supportsStartNotifyOverride else {
                        let target = hostLabel ?? "remote Host"
                        throw CLIRemoteHostBridge.BridgeError(
                            code: "unsupported_on_remote_host",
                            message: "Per-run --notify override on workflow start is not supported by '\(target)'. Update CtrlX on that Mac."
                        )
                    }
                    notifyOnCompletion = value
                } else {
                    notifyOnCompletion = nil
                }
                if let rawAllow = p["allow_directory_mismatch"], rawAllow != .null {
                    guard let value = rawAllow.boolValue else {
                        throw APIError.invalidParams("allow_directory_mismatch must be a boolean.")
                    }
                    if value {
                        throw APIError.invalidParams("Workflow Agents must share the same working directory on each Host. --allow-directory-mismatch is no longer supported.")
                    }
                    if !supportsDirectoryGuard {
                        let target = hostLabel ?? "This remote Host"
                        throw CLIRemoteHostBridge.BridgeError(
                            code: "unsupported_on_remote_host",
                            message: "\(target) is running an older version of CtrlX that does not support workflow directory guard options. Update CtrlX on \(target) and try again."
                        )
                    }
                }
                let allowDirectoryMismatch: Bool? = nil
                let presetOptions = try parsePresetOptions(for: id)
                let startRoomID = try optionalUUID(p, "room_id")
                if startRoomID != nil, !supportsRoomWorkflows || !supportsWorkflowEnhancements {
                    let target = hostLabel ?? "remote Host"
                    throw CLIRemoteHostBridge.BridgeError(
                        code: "unsupported_on_remote_host",
                        message: "Start-time --room-id is not supported by '\(target)'. Update CtrlX on that Mac."
                    )
                }
                if presetOptions?.acceptance == true, !supportsWorkflowAcceptance {
                    let target = hostLabel ?? "remote Host"
                    throw CLIRemoteHostBridge.BridgeError(
                        code: "unsupported_on_remote_host",
                        message: "Workflow acceptance testing is not supported by '\(target)'. Update CtrlX on that Mac."
                    )
                }
                if presetOptions != nil, !supportsWorkflowEnhancements {
                    let target = hostLabel ?? "remote Host"
                    throw CLIRemoteHostBridge.BridgeError(
                        code: "unsupported_on_remote_host",
                        message: "Built-in workflow preset options are not supported by '\(target)'. Update CtrlX on that Mac."
                    )
                }
                if presetOptions?.maximumRounds != nil, !supportsPresetMaxRounds {
                    let target = hostLabel ?? "remote Host"
                    throw CLIRemoteHostBridge.BridgeError(
                        code: "unsupported_on_remote_host",
                        message: "Custom --max-rounds for built-in workflows is not supported by '\(target)'. Update CtrlX on that Mac."
                    )
                }
                var initialInput: AgentWorkflowInput? = try p["initial_input"].map { try $0.decode(AgentWorkflowInput.self) }
                var additionalAttachmentIDs: [UUID]?
                if case let .array(rawAttachments) = p["attachment_ids"], !rawAttachments.isEmpty {
                    let parsedAttachmentIDs: [UUID] = try rawAttachments.map { item in
                        guard let raw = item.stringValue, let uuid = UUID(uuidString: raw) else {
                            throw APIError.invalidParams("Every entry in attachment_ids must be a valid UUID.")
                        }
                        return uuid
                    }
                    if var existing = initialInput {
                        var merged = existing.attachmentIDs
                        for uuid in parsedAttachmentIDs where !merged.contains(uuid) {
                            merged.append(uuid)
                        }
                        existing.attachmentIDs = merged
                        initialInput = existing
                    } else if supportsStartAttachmentMerge {
                        // Updated Hosts atomically merge `additionalAttachmentIDs` onto the saved
                        // definition's initialInput and record the caller's exact attachment choice
                        // for idempotent retries even after definition edits or deletion (R69, R70).
                        var deduplicated: [UUID] = []
                        for uuid in parsedAttachmentIDs where !deduplicated.contains(uuid) {
                            deduplicated.append(uuid)
                        }
                        additionalAttachmentIDs = deduplicated
                    } else {
                        // Baseline v13 Hosts lack server-side `additionalAttachmentIDs` merge and
                        // cannot distinguish preset vs appended attachments across definition edits
                        // or deletions; fail closed before sending any RPC (R69, R70).
                        let target = hostLabel ?? "remote Host"
                        throw CLIRemoteHostBridge.BridgeError(
                            code: "unsupported_on_remote_host",
                            message: "Appending --attachment without --task on workflow start is not supported by '\(target)'. Update CtrlX on that Mac or pass --task."
                        )
                    }
                }
                let roleBindings: [UUID: AgentWorkflowTarget]?
                if let rawBindings = p["role_bindings"] {
                    let decoded = try rawBindings.decode([String: AgentWorkflowTarget].self)
                    var map: [UUID: AgentWorkflowTarget] = [:]
                    for (k, v) in decoded {
                        guard let roleUUID = UUID(uuidString: k) else {
                            throw APIError.invalidParams("Invalid role UUID '\(k)' in role_bindings.")
                        }
                        guard map[roleUUID] == nil else {
                            throw APIError.invalidParams("Duplicate role UUID '\(roleUUID.uuidString)' in role_bindings.")
                        }
                        map[roleUUID] = v
                    }
                    roleBindings = map
                } else {
                    roleBindings = nil
                }
                let roleLaunchSpecs: [UUID: AgentWorkflowAgentLaunchSpec]?
                if let rawLaunchSpecs = p["role_launch_specs"] {
                    let decoded = try rawLaunchSpecs.decode([String: AgentWorkflowAgentLaunchSpec].self)
                    var map: [UUID: AgentWorkflowAgentLaunchSpec] = [:]
                    for (k, v) in decoded {
                        guard let roleUUID = UUID(uuidString: k) else {
                            throw APIError.invalidParams("Invalid role UUID '\(k)' in role_launch_specs.")
                        }
                        guard map[roleUUID] == nil else {
                            throw APIError.invalidParams("Duplicate role UUID '\(roleUUID.uuidString)' in role_launch_specs.")
                        }
                        if supportsDirectoryGuard, v.destination == .newRoom, v.workingDirectory == nil {
                            // Allow inheriting the saved definition's workflow workingDirectory;
                            // Host `applyingRoleOverrides` validates the resolved directory (D6).
                            try v.validate(fallbackWorkingDirectory: "/workflow-target")
                        } else {
                            try v.validate()
                        }
                        map[roleUUID] = v
                    }
                    roleLaunchSpecs = map
                } else {
                    roleLaunchSpecs = nil
                }
                if !supportsWorkflowEnhancements,
                   roleLaunchSpecs?.values.contains(where: \.usesEnhancementsFeature) == true {
                    let target = hostLabel ?? "remote Host"
                    throw CLIRemoteHostBridge.BridgeError(
                        code: "unsupported_on_remote_host",
                        message: "Workflow auto-create Fork and auto-recycle are not supported by '\(target)'. Update CtrlX on that Mac."
                    )
                }
                if startRoomID == nil, !supportsRequiredStartRoomID {
                    let target = hostLabel ?? "remote Host"
                    throw APIError.invalidParams(
                        "room_id is required to start a workflow run on '\(target)'. Update CtrlX on that Mac to replay legacy room-less starts safely, or inspect an existing run with workflow.run."
                    )
                }
                if !supportsDirectoryGuard {
                    let alreadyStarted: Bool
                    do {
                        alreadyStarted = try await send(.run(requestID)).run != nil
                    } catch {
                        if error.localizedDescription == "This workflow run no longer exists." {
                            alreadyStarted = false
                        } else {
                            throw error
                        }
                    }
                    if !alreadyStarted {
                        let savedDef: AgentWorkflowDefinition?
                        do {
                            savedDef = try await send(.definition(id)).definition
                        } catch {
                            if error.localizedDescription == "This workflow configuration no longer exists." {
                                savedDef = nil
                            } else {
                                throw error
                            }
                        }
                        if let savedDef, savedDef.revision == revision {
                            let baseDef: AgentWorkflowDefinition
                            if savedDef.isReadOnlyBuiltIn, let scenario = savedDef.builtInScenario {
                                var expanded = try scenario.builtInDefinition(hostID: savedDef.hostID, options: presetOptions)
                                expanded.revision = savedDef.revision
                                baseDef = expanded
                            } else if let presetOptions, !presetOptions.isEmpty {
                                throw APIError.invalidParams("Preset options are only supported for built-in workflow presets.")
                            } else {
                                baseDef = savedDef
                            }
                            let effective = try baseDef.applyingRoleOverrides(bindings: roleBindings, launchSpecs: roleLaunchSpecs, allowsCrossHost: true)
                            let needsDirectoryCheck = effective.normalizedWorkingDirectoryInput != nil
                                || effective.agentInstanceIDs.count > 1
                            if needsDirectoryCheck {
                                var remoteInstances: [AgentWorkflowInstance] = []
                                var offset = 0
                                while true {
                                    guard let page = try await send(.catalog(offset: offset)).instances else {
                                        throw CLIRemoteHostBridge.BridgeError(
                                            code: "remote_host_error",
                                            message: "Remote Host did not return Agent directory data required to verify workflow directories."
                                        )
                                    }
                                    remoteInstances.append(contentsOf: page.items)
                                    guard let next = page.nextOffset else { break }
                                    guard next > offset else {
                                        throw CLIRemoteHostBridge.BridgeError(
                                            code: "remote_host_error",
                                            message: "Remote Host returned an invalid Agent catalog pagination offset."
                                        )
                                    }
                                    offset = next
                                }
                                var sessionDirs: [AgentWorkflowSessionReference: String] = [:]
                                let needsRoomDirs = effective.agentInstanceIDs.contains { roleID in
                                    guard let spec = effective.launchSpec(for: roleID) else { return false }
                                    return spec.workingDirectory?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false
                                        && effective.normalizedWorkingDirectoryInput == nil
                                        && (spec.destination == .existingRoom || spec.destination == .followBoundRole)
                                }
                                if needsRoomDirs {
                                    guard let catalog = try await send(.launchCatalog(pluginID: nil, providerID: nil, refresh: true)).launchCatalog else {
                                        throw CLIRemoteHostBridge.BridgeError(
                                            code: "remote_host_error",
                                            message: "Remote Host did not return Room directory data required to verify workflow directories."
                                        )
                                    }
                                    for session in catalog.sessions {
                                        let ref = AgentWorkflowSessionReference(session.identity)
                                        if sessionDirs[ref] == nil {
                                            sessionDirs[ref] = session.directory
                                        }
                                    }
                                }
                                let check = AgentWorkflowDirectoryCheck.evaluate(
                                    definition: effective,
                                    instances: remoteInstances,
                                    sessionDirectories: sessionDirs,
                                    homeDirectory: remoteHomeDirectory
                                )
                                if check.requiresConfirmation {
                                    let target = hostLabel ?? "remote Host"
                                    throw CLIRemoteHostBridge.BridgeError(
                                        code: "unsupported_on_remote_host",
                                        message: "\(check.rejectionMessage()) Update CtrlX on '\(target)' or choose Agents in the same directory."
                                    )
                                }
                                if check.hasUnresolvedRoles, check.requiresUnresolvedDirectoryVerification {
                                    let target = hostLabel ?? "remote Host"
                                    throw CLIRemoteHostBridge.BridgeError(
                                        code: "remote_host_error",
                                        message: "Could not verify all participating role working directories on '\(target)'. Update CtrlX on that Mac or verify the target Room and Agents before starting."
                                    )
                                }
                            }
                        }
                    }
                }
                let hostID = try await expectedMutationHostID()
                let response = try await send(
                    .start(
                        definitionID: id,
                        expectedRevision: revision,
                        requestID: requestID,
                        authorizationExpiresAt: expiresAt,
                        initialInput: initialInput,
                        roleBindings: roleBindings,
                        roleLaunchSpecs: roleLaunchSpecs,
                        notifyOnAgentCompletion: notifyOnCompletion,
                        additionalAttachmentIDs: additionalAttachmentIDs,
                        allowDirectoryMismatch: allowDirectoryMismatch,
                        presetOptions: presetOptions,
                        startRoomID: startRoomID
                    ),
                    expectedHostID: hostID
                )
                if let rejection = response.startRejection {
                    throw WorkflowStartRejectedError(rejection: rejection)
                }
                return try encodeResponse(response)

            case "workflow.pause":
                try await authorizer.authorize(.operatorStandard, peer: peer)
                let id = try requireUUID(p, "id")
                guard let revision = p["revision"]?.intValue, revision >= 1 else {
                    throw APIError.invalidParams("revision >= 1 is required.")
                }
                let hostID = try await expectedMutationHostID()
                let response = try await send(.pause(id, expectedRevision: revision), expectedHostID: hostID)
                return try encodeResponse(response)

            case "workflow.resume":
                try await authorizer.authorize(.operatorStandard, peer: peer)
                let id = try requireUUID(p, "id")
                guard let revision = p["revision"]?.intValue, revision >= 1 else {
                    throw APIError.invalidParams("revision >= 1 is required.")
                }
                let roundLimit = p["round_limit"]?.intValue
                let hostID = try await expectedMutationHostID()
                if let expiresRaw = p["expires_at"]?.stringValue {
                    guard let expiresAt = ISO8601DateFormatter().date(from: expiresRaw) else {
                        throw APIError.invalidParams("expires_at must be an ISO-8601 timestamp.")
                    }
                    let response = try await send(
                        .renewAndResume(id, expectedRevision: revision, roundLimit: roundLimit, authorizationExpiresAt: expiresAt),
                        expectedHostID: hostID
                    )
                    return try encodeResponse(response)
                }
                let response = try await send(
                    .resume(id, expectedRevision: revision, roundLimit: roundLimit),
                    expectedHostID: hostID
                )
                return try encodeResponse(response)

            case "workflow.renew":
                try await authorizer.authorize(.operatorStandard, peer: peer)
                let id = try requireUUID(p, "id")
                guard let revision = p["revision"]?.intValue, revision >= 1 else {
                    throw APIError.invalidParams("revision >= 1 is required.")
                }
                guard
                    let expiresRaw = p["expires_at"]?.stringValue,
                    let expiresAt = ISO8601DateFormatter().date(from: expiresRaw) else {
                    throw APIError.invalidParams("expires_at must be an ISO-8601 timestamp.")
                }
                let hostID = try await expectedMutationHostID()
                let response = try await send(
                    .renewAndResume(id, expectedRevision: revision, roundLimit: p["round_limit"]?.intValue, authorizationExpiresAt: expiresAt),
                    expectedHostID: hostID
                )
                return try encodeResponse(response)

            case "workflow.remind":
                try await authorizer.authorize(.operatorStandard, peer: peer)
                let runID = try requireUUID(p, "run_id")
                guard let revision = p["revision"]?.intValue, revision >= 1 else {
                    throw APIError.invalidParams("revision >= 1 is required.")
                }
                let invocationID: UUID
                if let explicit = try optionalUUID(p, "invocation_id") {
                    invocationID = explicit
                } else {
                    var awaiting: [UUID] = []
                    var offset = 0
                    while true {
                        let pageResp = try await send(.invocations(runID: runID, offset: offset))
                        guard let page = pageResp.invocations else { break }
                        for inv in page.items where inv.awaitingStepCompletion {
                            awaiting.append(inv.id)
                        }
                        guard let next = page.nextOffset, next > offset else { break }
                        offset = next
                    }
                    guard awaiting.count == 1, let only = awaiting.first else {
                        if awaiting.isEmpty {
                            throw APIError.notFound("Workflow run \(runID.uuidString) has no invocation awaiting step completion.")
                        }
                        throw APIError.invalidParams("Workflow run \(runID.uuidString) has \(awaiting.count) invocations awaiting completion; specify an invocation UUID.")
                    }
                    invocationID = only
                }
                let hostID = try await expectedMutationHostID()
                let response = try await send(
                    .remindStep(runID: runID, invocationID: invocationID, expectedRevision: revision),
                    expectedHostID: hostID
                )
                return try encodeResponse(response)

            case "workflow.end":
                try await authorizer.authorize(.operatorStandard, peer: peer)
                let id = try requireUUID(p, "id")
                guard let revision = p["revision"]?.intValue, revision >= 1 else {
                    throw APIError.invalidParams("revision >= 1 is required.")
                }
                let hostID = try await expectedMutationHostID()
                let response = try await send(.end(id, expectedRevision: revision), expectedHostID: hostID)
                return try encodeResponse(response)

            case "workflow.delete_run":
                try await authorizer.authorize(.operatorStandard, peer: peer)
                let id = try requireUUID(p, "id")
                let revision: Int
                if let explicit = p["revision"]?.intValue {
                    guard explicit >= 1 else { throw APIError.invalidParams("revision >= 1 is required.") }
                    revision = explicit
                } else {
                    let runResp = try await send(.run(id))
                    guard let summary = runResp.run?.summary else {
                        throw APIError.notFound("Workflow run \(id.uuidString) not found.")
                    }
                    guard summary.status.isTerminal else {
                        throw APIError.invalidParams("Only completed or ended workflow runs can be deleted (current status: \(summary.status.rawValue)).")
                    }
                    revision = summary.revision
                }
                let hostID = try await expectedMutationHostID()
                let response = try await send(.deleteRun(id, expectedRevision: revision), expectedHostID: hostID)
                return try encodeResponse(response)

            case "workflow.accept_background":
                try await authorizer.authorize(.operatorStandard, peer: peer)
                let runID = try requireUUID(p, "run_id")
                guard
                    let revision = p["revision"]?.intValue, revision >= 1,
                    let sha256 = p["sha256"]?.stringValue, !sha256.isEmpty else {
                    throw APIError.invalidParams("revision >= 1 and sha256 are required.")
                }
                let invocationID: UUID
                if let explicit = try optionalUUID(p, "invocation_id") {
                    invocationID = explicit
                } else {
                    let runResp = try await send(.run(runID))
                    let candidates = runResp.backgroundResultInvocationIDs ?? []
                    guard candidates.count == 1, let only = candidates.first else {
                        if candidates.isEmpty {
                            throw APIError.notFound("Workflow run \(runID.uuidString) has no pending background result.")
                        }
                        throw APIError.invalidParams("Workflow run \(runID.uuidString) has \(candidates.count) background results; specify an invocation UUID.")
                    }
                    invocationID = only
                }
                let expectedTurnID = p["expected_turn_id"]?.stringValue
                if p["expected_turn_id"] != nil {
                    guard let expectedTurnID, !expectedTurnID.isEmpty else {
                        throw APIError.invalidParams("expected_turn_id must be a non-empty string.")
                    }
                }
                let confirmedLiveProcess = p["confirmed_live_process"]?.boolValue
                if p["confirmed_live_process"] != nil, confirmedLiveProcess == nil {
                    throw APIError.invalidParams("confirmed_live_process must be a boolean.")
                }
                let confirmedLaterConversation = p["confirmed_later_conversation"]?.boolValue
                if p["confirmed_later_conversation"] != nil, confirmedLaterConversation == nil {
                    throw APIError.invalidParams("confirmed_later_conversation must be a boolean.")
                }
                let confirmedUnrequestedCompletion = p["confirmed_unrequested_completion"]?.boolValue
                if p["confirmed_unrequested_completion"] != nil, confirmedUnrequestedCompletion == nil {
                    throw APIError.invalidParams("confirmed_unrequested_completion must be a boolean.")
                }
                let hostID = try await expectedMutationHostID()
                let response = try await send(
                    .acceptBackgroundResult(
                        runID: runID,
                        invocationID: invocationID,
                        expectedRevision: revision,
                        sha256: sha256,
                        expectedTurnID: expectedTurnID,
                        confirmedLiveProcess: confirmedLiveProcess,
                        confirmedLaterConversation: confirmedLaterConversation,
                        confirmedUnrequestedCompletion: confirmedUnrequestedCompletion
                    ),
                    expectedHostID: hostID
                )
                return try encodeResponse(response)

            case "workflow.decide_approval":
                let runID = try requireUUID(p, "run_id")
                let invocationID: UUID = if p["invocation_id"] != nil {
                    try requireUUID(p, "invocation_id")
                } else {
                    try requireUUID(p, "approval_id")
                }
                guard let approve = p["approve"]?.boolValue else {
                    throw APIError.invalidParams("boolean approve is required.")
                }
                let explicitRevision = p["revision"]?.intValue
                if let explicitRevision, explicitRevision < 1 {
                    throw APIError.invalidParams("revision must be >= 1.")
                }
                let note = p["note"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)

                // Read the current run + proposal BEFORE showing the Tier 3B confirmation
                // dialog so the human reviewer sees the exact target, action, verification
                // state, and proposal content, and stale proposals fail before prompting.
                let runResp = try await send(.run(runID))
                guard let runState = runResp.run else {
                    throw APIError.notFound("Workflow run '\(runID.uuidString)' not found.")
                }
                let revision = explicitRevision ?? runState.summary.revision
                guard
                    runState.summary.revision == revision,
                    runState.summary.pendingApprovalID == invocationID,
                    let approval = runState.approvals?[invocationID],
                    approval.approved == nil else {
                    throw AgentWorkflowError("The approval changed. Reload the workflow before deciding.")
                }
                let proposalText = try? await send(
                    .text(runID: runID, invocationID: invocationID, part: .input, offset: 0)
                ).text?.text
                let verb = approve ? "Approve" : "Reject"
                let message = buildApprovalPromptMessage(
                    verb: verb,
                    state: runState,
                    invocationID: invocationID,
                    approval: approval,
                    revision: revision,
                    proposalText: proposalText,
                    note: note,
                    hostLabel: hostLabel
                )
                try await authorizer.authorize(
                    .operatorHumanConfirmed(
                        title: "\(verb) Workflow Gate?",
                        message: message
                    ),
                    peer: peer
                )
                let hostID = try optionalUUID(p, "expected_host_id") ?? runResp.hostID
                let operatorName: String
                if let note, !note.isEmpty {
                    let boundedNote = String(note.prefix(120))
                    operatorName = "CLI Operator (\(boundedNote))"
                } else {
                    operatorName = "CLI Operator"
                }
                let response = try await send(
                    .decideApproval(runID: runID, invocationID: invocationID, expectedRevision: revision, approve: approve),
                    expectedHostID: hostID,
                    operatorName: operatorName
                )
                return try encodeResponse(response)

            case "workflow.attachment.upload":
                try await authorizer.authorize(.operatorStandard, peer: peer)
                guard let path = p["path"]?.stringValue, path.hasPrefix("/") else {
                    throw APIError.invalidParams("Absolute file path is required.")
                }
                let fileURL = URL(fileURLWithPath: path)
                let explicitName = p["name"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
                let name = (explicitName?.isEmpty == false ? explicitName! : fileURL.lastPathComponent)
                let explicitMediaType = p["media_type"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
                // Reuse the shared extension-to-MIME mapping when `--media-type` is omitted so
                // video/audio/Markdown files keep their real media type and unknown types fail clearly (R65).
                let mediaType: String
                if let explicitMediaType, !explicitMediaType.isEmpty {
                    mediaType = explicitMediaType
                } else {
                    mediaType = try AgentWorkflowEndpoint.attachmentMediaType(for: fileURL)
                }

                // Stream regular files up to `FileBrowserLimits.maximumUploadBytes` (1 GiB) in
                // bounded chunks rather than buffering the entire file under the 2 MiB text cap (R66).
                let stream = try openAttachmentStream(path, FileBrowserLimits.maximumUploadBytes)
                defer { stream.close() }
                guard stream.size > 0 else {
                    throw AgentWorkflowError("Choose a non-empty regular file up to 1 GiB.")
                }

                let uploadID = UUID()
                let hostID = try await expectedMutationHostID()

                // Only buffer small PNG/JPEG candidates (<= 512 KiB) to test whether they fit
                // `AgentWorkflowWire.imageEncodedBytes` for the single-shot `.image` fast path (R64, R66).
                var bufferedSmallImage: (data: Data, sha256: String)?
                var singleImageOperation: ManageAgentWorkflows.Operation?
                if ["image/png", "image/jpeg"].contains(mediaType), stream.size <= SendDroppedFiles.maxRawBytes {
                    var data = Data()
                    data.reserveCapacity(stream.size)
                    while data.count < stream.size {
                        try Task.checkCancellation()
                        let remaining = stream.size - data.count
                        let toRead = min(AgentWorkflowWire.attachmentChunkBytes, remaining)
                        guard let chunk = try await stream.readChunk(toRead), !chunk.isEmpty else {
                            throw AgentWorkflowError("The source file changed during upload.")
                        }
                        data.append(chunk)
                    }
                    if let extra = try await stream.readChunk(1), !extra.isEmpty {
                        throw AgentWorkflowError("The source file changed during upload.")
                    }
                    try stream.verifyUnchanged()
                    let sha256 = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
                    bufferedSmallImage = (data, sha256)
                    let candidateOp = ManageAgentWorkflows.Operation.uploadAttachment(
                        .image(id: uploadID, name: name, mediaType: mediaType, data: data, sha256: sha256)
                    )
                    if (try? JSONEncoder().encode(ManageAgentWorkflows(candidateOp, expectedHostID: hostID)).count) ?? Int.max <= AgentWorkflowWire.imageEncodedBytes {
                        singleImageOperation = candidateOp
                    }
                }

                try Task.checkCancellation()
                let response: AgentWorkflowResponse
                let expectedSHA256: String
                do {
                    if let singleImageOperation, let bufferedSmallImage {
                        expectedSHA256 = bufferedSmallImage.sha256
                        response = try await perform(.init(singleImageOperation, expectedHostID: hostID), "CLI")
                    } else {
                        let beginResp = try await perform(
                            .init(.uploadAttachment(.begin(id: uploadID, name: name, mediaType: mediaType, size: stream.size)), expectedHostID: hostID),
                            "CLI"
                        )
                        guard beginResp.uploadedOffset == 0 else {
                            throw AgentWorkflowError("The Host could not start the attachment upload.")
                        }
                        var offset = 0
                        if let bufferedSmallImage {
                            while offset < bufferedSmallImage.data.count {
                                try Task.checkCancellation()
                                let end = min(offset + AgentWorkflowWire.attachmentChunkBytes, bufferedSmallImage.data.count)
                                let chunk = Data(bufferedSmallImage.data[offset..<end])
                                let appendResp = try await perform(
                                    .init(.uploadAttachment(.append(id: uploadID, offset: offset, data: chunk)), expectedHostID: hostID),
                                    "CLI"
                                )
                                offset = end
                                guard appendResp.uploadedOffset == offset else {
                                    throw AgentWorkflowError("The Host could not acknowledge the attachment chunk.")
                                }
                            }
                            expectedSHA256 = bufferedSmallImage.sha256
                        } else {
                            var hasher = SHA256()
                            while offset < stream.size {
                                try Task.checkCancellation()
                                let remaining = stream.size - offset
                                let toRead = min(AgentWorkflowWire.attachmentChunkBytes, remaining)
                                guard let chunk = try await stream.readChunk(toRead), !chunk.isEmpty else {
                                    throw AgentWorkflowError("The source file changed during upload.")
                                }
                                hasher.update(data: chunk)
                                let appendResp = try await perform(
                                    .init(.uploadAttachment(.append(id: uploadID, offset: offset, data: chunk)), expectedHostID: hostID),
                                    "CLI"
                                )
                                offset += chunk.count
                                guard appendResp.uploadedOffset == offset else {
                                    throw AgentWorkflowError("The Host could not acknowledge the attachment chunk.")
                                }
                            }
                            if let extra = try await stream.readChunk(1), !extra.isEmpty {
                                throw AgentWorkflowError("The source file changed during upload.")
                            }
                            try stream.verifyUnchanged()
                            expectedSHA256 = hasher.finalize().map { String(format: "%02x", $0) }.joined()
                        }
                        try Task.checkCancellation()
                        try stream.verifyUnchanged()
                        response = try await perform(
                            .init(.uploadAttachment(.finish(id: uploadID, sha256: expectedSHA256)), expectedHostID: hostID),
                            "CLI"
                        )
                    }
                    guard
                        response.uploadedOffset == stream.size,
                        let attachment = response.attachments?.first,
                        response.attachments?.count == 1,
                        attachment.id == uploadID,
                        attachment.name == name,
                        attachment.mediaType == mediaType,
                        attachment.byteCount == Int64(stream.size),
                        attachment.sha256 == expectedSHA256 else {
                        throw AgentWorkflowError("The Host returned an invalid attachment receipt.")
                    }
                    try Task.checkCancellation()
                } catch {
                    await Task { @MainActor in
                        _ = try? await perform(.init(.uploadAttachment(.cancel(id: uploadID)), expectedHostID: hostID), "CLI")
                        _ = try? await perform(.init(.discardAttachments([uploadID]), expectedHostID: hostID), "CLI")
                    }.value
                    throw error
                }
                var encoded = try encodeResponse(response)
                encoded["attachment_id"] = .string((response.attachments?.first?.id ?? uploadID).uuidString)
                return encoded

            case "workflow.attachment.discard":
                try await authorizer.authorize(.operatorStandard, peer: peer)
                let id = try requireUUID(p, "id")
                let hostID = try await expectedMutationHostID()
                let response = try await perform(.init(.discardAttachments([id]), expectedHostID: hostID), "CLI")
                return try encodeResponse(response)

            default:
                throw APIError.invalidParams("Unsupported workflow method: \(request.method)")
            }
        }

        // MARK: - Pagination & Approval Inspection Helpers

        package static func fetchAllDefinitions(
            perform: @escaping @MainActor (ManageAgentWorkflows, String) async throws -> AgentWorkflowResponse,
            roomWorkflowVersion: Int? = AgentWorkflowWire.roomWorkflowVersion,
            workflowEnhancementsVersion: Int? = AgentWorkflowWire.enhancementsVersion,
            workflowAcceptanceVersion: Int? = AgentWorkflowWire.acceptanceVersion
        ) async throws -> (items: [AgentWorkflowDefinitionSummary], hostID: UUID) {
            var all: [AgentWorkflowDefinitionSummary] = []
            var offset = 0
            var resolvedHostID: UUID?
            var seenOffsets = Set<Int>()
            while seenOffsets.insert(offset).inserted {
                let resp = try await perform(
                    .init(
                        .definitions(offset: offset),
                        roomWorkflowVersion: roomWorkflowVersion,
                        workflowEnhancementsVersion: workflowEnhancementsVersion,
                        workflowAcceptanceVersion: workflowAcceptanceVersion
                    ),
                    "CLI"
                )
                resolvedHostID = resp.hostID
                if let page = resp.definitions {
                    all.append(contentsOf: page.items)
                    if let next = page.nextOffset {
                        offset = next
                        continue
                    }
                }
                break
            }
            guard let hostID = resolvedHostID else {
                throw AgentWorkflowError("Workflows are unavailable.")
            }
            return (all, hostID)
        }

        package static func fetchAllRuns(
            perform: @escaping @MainActor (ManageAgentWorkflows, String) async throws -> AgentWorkflowResponse,
            roomWorkflowVersion: Int? = AgentWorkflowWire.roomWorkflowVersion,
            workflowEnhancementsVersion: Int? = AgentWorkflowWire.enhancementsVersion,
            workflowAcceptanceVersion: Int? = AgentWorkflowWire.acceptanceVersion
        ) async throws -> (items: [AgentWorkflowRunSummary], hostID: UUID) {
            var all: [AgentWorkflowRunSummary] = []
            var offset = 0
            var resolvedHostID: UUID?
            var seenOffsets = Set<Int>()
            while seenOffsets.insert(offset).inserted {
                let resp = try await perform(
                    .init(
                        .runs(offset: offset),
                        roomWorkflowVersion: roomWorkflowVersion,
                        workflowEnhancementsVersion: workflowEnhancementsVersion,
                        workflowAcceptanceVersion: workflowAcceptanceVersion
                    ),
                    "CLI"
                )
                resolvedHostID = resp.hostID
                if let page = resp.runs {
                    all.append(contentsOf: page.items)
                    if let next = page.nextOffset {
                        offset = next
                        continue
                    }
                }
                break
            }
            guard let hostID = resolvedHostID else {
                throw AgentWorkflowError("Workflows are unavailable.")
            }
            return (all, hostID)
        }

        package static func buildApprovalRecord(
            state: AgentWorkflowRunState,
            invocationID: UUID,
            proposalText: String?
        ) -> [String: JSONValue] {
            let approval = state.approvals?[invocationID]
            let gateNode = state.nodes.first { $0.invocation?.id == invocationID }
            let actionNode = approval.flatMap { app in state.nodes.first { $0.id == app.actionID } }
            let iso = ISO8601DateFormatter()
            var record: [String: JSONValue] = [
                "run_id": .string(state.summary.id.uuidString),
                "run_revision": .int(state.summary.revision),
                "workflow_name": .string(state.summary.name),
                "invocation_id": .string(invocationID.uuidString),
                "approval_id": .string(invocationID.uuidString),
                "node_id": gateNode.map { .string($0.id.uuidString) } ?? .null,
                "gate_name": gateNode.map { .string($0.name) } ?? .null,
                "action_node_id": approval.map { .string($0.actionID.uuidString) } ?? .null,
                "action_node_name": actionNode.map { .string($0.name) } ?? .null,
                "target_agent": approval.map { .string($0.target.displayName) } ?? .null,
                "target_directory": approval.map { .string($0.target.workingDirectory) } ?? .null,
                "target_plugin_id": approval.map { .string($0.target.pluginID) } ?? .null,
                "round": .int(gateNode?.invocation?.round ?? state.summary.round),
                "status": .string(gateNode?.invocation?.status.rawValue ?? state.summary.status.rawValue),
                "expires_at": approval.map { .string(iso.string(from: $0.expiresAt)) } ?? .null,
                "artifacts_verified": approval?.artifactsVerified.map(JSONValue.bool) ?? .null,
            ]
            if let proposalText, !proposalText.isEmpty {
                if let parsed = AgentWorkflowCandidate.extractProposal(from: proposalText) {
                    record["action_summary"] = .string(String(parsed.action.prefix(500)))
                    record["candidate_target"] = .string(parsed.candidate.target)
                    record["candidate_commit"] = .string(parsed.candidate.commit)
                    record["candidate_risk"] = .string(String(parsed.candidate.risk.prefix(300)))
                    record["candidate_artifact_count"] = .int(parsed.candidate.artifacts.count)
                }
                record["proposal_excerpt"] = .string(String(proposalText.prefix(600)))
            } else {
                record["proposal_excerpt"] = .null
            }
            return record
        }

        package static func buildApprovalPromptMessage(
            verb: String,
            state: AgentWorkflowRunState,
            invocationID: UUID,
            approval: AgentWorkflowApproval,
            revision: Int,
            proposalText: String?,
            note: String?,
            hostLabel: String?
        ) -> String {
            let actionNode = state.nodes.first { $0.id == approval.actionID }
            let iso = ISO8601DateFormatter()
            var lines: [String] = []
            if let hostLabel, !hostLabel.isEmpty {
                lines.append("Host: \(hostLabel)")
            }
            lines.append("\(verb) workflow '\(state.summary.name)' (run \(state.summary.id.uuidString), revision \(revision), invocation \(invocationID.uuidString))")
            lines.append("Action: \(actionNode?.name ?? approval.actionID.uuidString)")
            lines.append("Target Agent: \(approval.target.displayName) [\(approval.target.pluginID)] in \(approval.target.workingDirectory)")
            let verifiedLabel = switch approval.artifactsVerified {
            case true: "Verified against Git HEAD and SHA-256"
            case false: "Not verified"
            case nil: "Not required"
            }
            lines.append("Artifacts: \(verifiedLabel)")
            lines.append("Expires: \(iso.string(from: approval.expiresAt))")
            if let note, !note.isEmpty {
                lines.append("Note: \(String(note.prefix(200)))")
            }
            if let proposalText, !proposalText.isEmpty {
                if let parsed = AgentWorkflowCandidate.extractProposal(from: proposalText) {
                    lines.append("Proposed Action: \(String(parsed.action.prefix(280)))")
                    lines.append("Candidate: target=\(parsed.candidate.target), commit=\(String(parsed.candidate.commit.prefix(12))), artifacts=\(parsed.candidate.artifacts.count), risk=\(String(parsed.candidate.risk.prefix(180)))")
                } else {
                    lines.append("Proposal:\n\(String(proposalText.prefix(400)))")
                }
            }
            return lines.joined(separator: "\n")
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

        private static func encodeResponse(_ response: AgentWorkflowResponse) throws -> [String: JSONValue] {
            guard case let .object(dict) = try JSONValue(encoding: response) else {
                return try ["response": JSONValue(encoding: response)]
            }
            return dict
        }
    }
#endif
