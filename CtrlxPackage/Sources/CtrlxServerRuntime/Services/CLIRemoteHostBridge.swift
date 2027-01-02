#if os(macOS)
    import CtrlxServerCore
    import CtrlxServerWorkflows
    import CryptoKit
    import CtrlxCore
    import CtrlxNetworking
    import CtrlxPluginProtocol
    import Dependencies
    import Foundation

    /// Cross-Host CLI bridge executing `--host <pairID>` requests over the local
    /// Mac App's already-authenticated E2EE `ViewerConnection` channel.
    ///
    /// Security & compatibility invariants:
    /// - Never auto-reconnects an offline paired Host (`host_offline`).
    /// - Single source of truth: `RemoteMethod` drives BOTH `system.capabilities`
    ///   (filtered dynamically by `SessionStateMessage?`) and exhaustive dispatch,
    ///   making advertised-but-unimplemented methods structurally impossible.
    /// - All remote mutations require Tier 3A non-Agent operator authority;
    ///   high-risk remote mutations require Tier 3B human confirmation displaying
    ///   both the target Host display name and exact `pairID`.
    @MainActor
    package enum CLIRemoteHostBridge {
        package enum RemoteMethod: String, CaseIterable, Sendable {
            case systemCapabilities = "system.capabilities"
            case sessionList = "session.list"
            case sessionCreate = "session.create"
            case sessionSelect = "session.select"
            case sessionRename = "session.rename"
            case sessionClose = "session.close"
            case sessionSetTitle = "session.set_title"
            case sessionSetColor = "session.set_color"
            case sessionSetEmoji = "session.set_emoji"
            case sessionSetPinned = "session.set_pinned"
            case sessionSetState = "session.set_state"
            case windowList = "window.list"
            case windowCreate = "window.create"
            case windowSelect = "window.select"
            case windowClose = "window.close"
            case windowSetName = "window.set_name"
            case windowMoveToRoom = "window.move_to_room"
            case windowReorder = "window.reorder"
            case paneList = "pane.list"
            case paneCapture = "pane.capture"
            case paneSplit = "pane.split"
            case paneSelect = "pane.select"
            case paneResize = "pane.resize"
            case paneProcesses = "pane.processes"
            case roomTabLayout = "room.tab_layout"
            case roomWorkbenchLayout = "room.workbench_layout"
            case inputSendText = "input.send_text"
            case inputSendKey = "input.send_key"
            case inputPaste = "input.paste"
            case inputSendRaw = "input.send_raw"
            case inputDropFiles = "input.drop_files"
            case projectList = "project.list"
            case projectStart = "project.start"
            case hostDashboard = "host.dashboard"
            case agentInspect = "agent.inspect"
            case agentTitleSync = "agent.title.sync"
            case agentModelList = "agent.model.list"
            case agentModelSet = "agent.model.set"
            case agentModelShortcuts = "agent.model.shortcuts"
            case agentYoloGet = "agent.yolo.get"
            case agentYoloSet = "agent.yolo.set"
            case agentHooksTrust = "agent.hooks.trust"
            case agentMarkHandled = "agent.mark_handled"
            case agentRestart = "agent.restart"
            case agentRecover = "agent.recover"
            case agentHandoffRetry = "agent.handoff.retry"
            case agentFormList = "agent.form.list"
            case agentFormRespond = "agent.form.respond"
            case notesRooms = "notes.rooms"
            case notesList = "notes.list"
            case notesGet = "notes.get"
            case notesCreate = "notes.create"
            case notesUpdate = "notes.update"
            case notesPatch = "notes.patch"
            case notesThumbnail = "notes.thumbnail"
            case notesSetStatus = "notes.setStatus"
            case notesSetReminderDate = "notes.setReminderDate"
            case notesDelete = "notes.delete"
            case filesTabs = "files.tabs"
            case filesOpen = "files.open"
            case filesClose = "files.close"
            case filesList = "files.list"
            case filesInfo = "files.info"
            case filesRepoInfo = "files.repo_info"
            case filesRead = "files.read"
            case filesDownload = "files.download"
            case filesSaveMarkdown = "files.save_markdown"
            case filesUpload = "files.upload"
            case filesSearch = "files.search"
            case resourcesList = "resources.list"
            case resourcesAgents = "resources.agents"
            case resourcesOpen = "resources.open"
            case resourcesSendPath = "resources.send_path"
            case resourcesAuthorize = "resources.authorize"
            case resourcesRevoke = "resources.revoke"
            case resourcesReturnControl = "resources.return_control"
            case resourcesCloseRoom = "resources.close_room"
            case workflowLaunchCatalog = "workflow.launch_catalog"
            case workflowList = "workflow.list"
            case workflowShow = "workflow.show"
            case workflowRuns = "workflow.runs"
            case workflowRun = "workflow.run"
            case workflowInvocations = "workflow.invocations"
            case workflowText = "workflow.text"
            case workflowApprovals = "workflow.approvals"
            case workflowBackgroundResult = "workflow.background_result"
            case workflowValidate = "workflow.validate"
            case workflowSave = "workflow.save"
            case workflowDelete = "workflow.delete"
            case workflowStart = "workflow.start"
            case workflowPause = "workflow.pause"
            case workflowResume = "workflow.resume"
            case workflowRenew = "workflow.renew"
            case workflowRemind = "workflow.remind"
            case workflowEnd = "workflow.end"
            case workflowDeleteRun = "workflow.delete_run"
            case workflowAcceptBackground = "workflow.accept_background"
            case workflowDecideApproval = "workflow.decide_approval"
            case workflowAttachmentUpload = "workflow.attachment.upload"
            case workflowAttachmentDiscard = "workflow.attachment.discard"
            case scheduleList = "schedule.list"
            case scheduleShow = "schedule.show"
            case scheduleHistory = "schedule.history"
            case scheduleCreate = "schedule.create"
            case scheduleUpdate = "schedule.update"
            case scheduleEnable = "schedule.enable"
            case scheduleDisable = "schedule.disable"
            case scheduleDelete = "schedule.delete"
            case scheduleRunNow = "schedule.run_now"
            case orbiterList = "orbiter.list"
            case orbiterDirectory = "orbiter.directory"
            case orbiterShow = "orbiter.show"
            case orbiterSettings = "orbiter.settings"
            case orbiterHistory = "orbiter.history"
            case orbiterDraft = "orbiter.draft"
            case orbiterPrepare = "orbiter.prepare"
            case orbiterSave = "orbiter.save"
            case orbiterSetState = "orbiter.set_state"
            case orbiterRunNow = "orbiter.run_now"
            case orbiterClearBaseline = "orbiter.clear_baseline"
            case orbiterSend = "orbiter.send"
            case orbiterRestore = "orbiter.restore"
            case orbiterOpen = "orbiter.open"
            case orbiterDismissSuggestion = "orbiter.dismiss_suggestion"
            case orbiterMainStatus = "orbiter.main.status"
            case orbiterMainSetEnabled = "orbiter.main.set_enabled"
            case orbiterMainCreate = "orbiter.main.create"
            case orbiterMainReset = "orbiter.main.reset"
            case orbiterMainClearUnstarted = "orbiter.main.clear_unstarted"

            package var isReadOnly: Bool {
                switch self {
                case .systemCapabilities,
                     .sessionList,
                     .windowList,
                     .paneList,
                     .paneCapture,
                     .paneProcesses,
                     .projectList,
                     .hostDashboard,
                     .agentInspect,
                     .agentModelList,
                     .agentYoloGet,
                     .agentFormList,
                     .notesRooms,
                     .notesList,
                     .notesGet,
                     .notesThumbnail,
                     .filesTabs,
                     .filesList,
                     .filesInfo,
                     .filesRepoInfo,
                     .filesRead,
                     .filesDownload,
                     .filesSearch,
                     .resourcesList,
                     .resourcesAgents,
                     .workflowLaunchCatalog,
                     .workflowList,
                     .workflowShow,
                     .workflowRuns,
                     .workflowRun,
                     .workflowInvocations,
                     .workflowText,
                     .workflowApprovals,
                     .workflowBackgroundResult,
                     .workflowValidate,
                     .scheduleList,
                     .scheduleShow,
                     .scheduleHistory,
                     .orbiterList,
                     .orbiterDirectory,
                     .orbiterShow,
                     .orbiterSettings,
                     .orbiterHistory,
                     .orbiterDraft,
                     .orbiterMainStatus:
                    true
                default:
                    false
                }
            }

            package var delegatesToWorkflowService: Bool {
                rawValue.hasPrefix("workflow.")
            }

            package var delegatesToScheduleService: Bool {
                rawValue.hasPrefix("schedule.")
            }

            package var delegatesToOrbiterService: Bool {
                rawValue.hasPrefix("orbiter.")
            }

            /// Whether the target Host's negotiated `SessionStateMessage` supports this method.
            package func isSupported(by state: SessionStateMessage?) -> Bool {
                guard let state else {
                    // Before the first snapshot arrives, only unconditional base methods are advertised.
                    return !requiresCapabilityFlag
                }
                switch self {
                case .hostDashboard:
                    return state.supportsDashboard == true
                case .sessionSelect:
                    return state.supportsRemoteSessionSelect == true
                case .sessionSetPinned:
                    return state.supportsSessionPinning == true
                case .windowMoveToRoom:
                    return state.agentTabMoves != nil
                case .paneCapture:
                    return state.supportsRemotePaneCapture == true
                case .paneResize:
                    return state.supportsTerminalFit == true
                case .inputPaste,
                     .inputDropFiles:
                    return state.supportsTerminalPaste == true
                case .agentTitleSync:
                    return (state.agentControlProtocolVersion ?? 0) >= 2
                case .agentModelList:
                    return state.supportsAgentModelControls == true
                case .agentModelSet:
                    return state.supportsAgentModelControls == true && (state.agentControlProtocolVersion ?? 0) >= 2
                case .agentModelShortcuts:
                    return state.supportsAgentModelControls == true && state.agentModelShortcuts != nil
                case .agentHooksTrust:
                    return state.supportsAgentHookTrust == true
                case .agentRestart:
                    return state.supportsAgentRestart == true
                case .agentHandoffRetry:
                    return state.supportsAgentHandoff == true
                case .notesRooms,
                     .notesList,
                     .notesGet,
                     .notesCreate,
                     .notesUpdate,
                     .notesPatch,
                     .notesThumbnail,
                     .notesDelete:
                    return state.roomNotesRevision != nil
                case .notesSetStatus:
                    return state.roomNotesRevision != nil && state.supportsRoomNoteStatus == true
                case .notesSetReminderDate:
                    return state.roomNotesRevision != nil && state.supportsRoomNoteDates == true
                case .filesTabs,
                     .filesOpen,
                     .filesClose,
                     .filesList,
                     .filesInfo,
                     .filesSearch:
                    return state.supportsFileBrowsing == true
                case .filesRepoInfo:
                    return state.supportsFileBrowsing == true && state.supportsRepositoryFileLinks == true
                case .filesRead,
                     .filesDownload:
                    return state.supportsFileDownloads == true
                case .filesSaveMarkdown:
                    return state.supportsMarkdownEditing == true
                case .filesUpload:
                    return state.supportsFileUploads == true
                case .resourcesAuthorize:
                    return state.supportsResourceAuthorization == true
                case .resourcesAgents,
                     .resourcesOpen,
                     .resourcesSendPath,
                     .resourcesRevoke,
                     .resourcesReturnControl,
                     .resourcesCloseRoom:
                    return state.independentResources != nil || state.supportsResourceAuthorization == true
                case .workflowLaunchCatalog,
                     .workflowList,
                     .workflowShow,
                     .workflowRuns,
                     .workflowRun,
                     .workflowInvocations,
                     .workflowText,
                     .workflowApprovals,
                     .workflowBackgroundResult,
                     .workflowValidate,
                     .workflowSave,
                     .workflowDelete,
                     .workflowStart,
                     .workflowPause,
                     .workflowResume,
                     .workflowRenew,
                     .workflowRemind,
                     .workflowEnd,
                     .workflowDeleteRun,
                     .workflowAcceptBackground,
                     .workflowDecideApproval,
                     .workflowAttachmentUpload,
                     .workflowAttachmentDiscard:
                    return (state.agentWorkflowVersion ?? 0) == AgentWorkflowWire.version
                case .scheduleList,
                     .scheduleShow,
                     .scheduleHistory,
                     .scheduleCreate,
                     .scheduleUpdate,
                     .scheduleEnable,
                     .scheduleDisable,
                     .scheduleDelete,
                     .scheduleRunNow:
                    return (state.agentScheduleVersion ?? 0) == AgentScheduleWire.version
                case .orbiterList,
                     .orbiterDirectory,
                     .orbiterShow,
                     .orbiterSettings,
                     .orbiterHistory,
                     .orbiterDraft,
                     .orbiterPrepare,
                     .orbiterSave,
                     .orbiterSetState,
                     .orbiterRunNow,
                     .orbiterClearBaseline,
                     .orbiterSend,
                     .orbiterRestore,
                     .orbiterOpen,
                     .orbiterDismissSuggestion,
                     .orbiterMainStatus,
                     .orbiterMainSetEnabled,
                     .orbiterMainCreate,
                     .orbiterMainReset,
                     .orbiterMainClearUnstarted:
                    return (state.orbieChatVersion ?? 0) == OrbieChatWire.version
                default:
                    return true
                }
            }

            private var requiresCapabilityFlag: Bool {
                switch self {
                case .systemCapabilities,
                     .sessionList,
                     .sessionCreate,
                     .sessionRename,
                     .sessionClose,
                     .sessionSetTitle,
                     .sessionSetColor,
                     .sessionSetEmoji,
                     .sessionSetState,
                     .windowList,
                     .windowCreate,
                     .windowSelect,
                     .windowClose,
                     .windowSetName,
                     .windowReorder,
                     .paneList,
                     .paneSplit,
                     .paneSelect,
                     .paneProcesses,
                     .roomTabLayout,
                     .roomWorkbenchLayout,
                     .inputSendText,
                     .inputSendKey,
                     .inputSendRaw,
                     .projectList,
                     .projectStart,
                     .agentInspect,
                     .agentYoloGet,
                     .agentYoloSet,
                     .agentMarkHandled,
                     .agentRecover,
                     .agentFormList,
                     .agentFormRespond,
                     .resourcesList:
                    false
                default:
                    true
                }
            }
        }

        package static var bridgedMethods: [String] {
            RemoteMethod.allCases.map(\.rawValue)
        }

        /// Single source of truth shared by `LiveAPISocketServer` (peer capture) and
        /// `AppCoordinator` (request routing) to determine whether a JSON-RPC request
        /// targets a paired remote Host (R35).
        package nonisolated static func remoteHostID(in request: JSONRPCRequest) -> String? {
            guard
                request.method != "host.workspace",
                let targetHost = request.params["host"]?.stringValue,
                !targetHost.isEmpty,
                targetHost != "local" else {
                return nil
            }
            return targetHost
        }

        package static func capabilities(for state: SessionStateMessage?) -> [String] {
            RemoteMethod.allCases.filter { $0.isSupported(by: state) }.map(\.rawValue)
        }

        /// Injectable transport abstraction so both production `ViewerConnection`
        /// and unit tests exercise the exact same dispatch, validation, and gating logic.
        package struct Transport {
            package let pairID: String
            package let hostName: String
            package let state: SessionStateMessage?
            package let hasReceivedState: () -> Bool
            package let rooms: () -> [RemoteRoom]
            package let roomNamed: (String) -> RemoteRoom?
            package let windows: () -> [TmuxWindow]
            package let panes: () -> [PaneState]
            package let paneState: (String) -> PaneState?
            package let projects: () -> [AgentProject]
            package let sendCommand: (CommandType, String, TimeInterval) async throws -> CommandResponseMessage
            package let submitAgentResponse: (String, String, String, AgentResponse) async -> Bool
            package var revealRemotePane: ((String) -> Void)?
        }

        package static func handle(
            _ request: JSONRPCRequest,
            pairID: String,
            peer: PluginIngressPeer?,
            coordinator: AppCoordinator
        ) async -> JSONRPCResponse {
            guard let pairedHost = coordinator.settings.pairedHosts.first(where: { $0.id == pairID }) else {
                return .notFound(id: request.id, "Unknown paired Host '\(pairID)'. Run `ctrlx hosts list`.")
            }
            guard
                let connection = coordinator.viewerConnectionManager?.connection(for: pairID),
                connection.isHostConnected else {
                return .init(
                    id: request.id,
                    error: .init(
                        code: "host_offline",
                        message: "Paired Host '\(pairedHost.displayName)' (\(pairID)) is offline. Run `ctrlx hosts reconnect \(pairID)` first."
                    )
                )
            }
            let store = coordinator.remoteRoomStore
            let state = store?.latestSessionStateByHost[pairID]
            let transport = Transport(
                pairID: pairID,
                hostName: pairedHost.displayName,
                state: state,
                hasReceivedState: { store?.hasReceivedState(for: pairID) == true },
                rooms: { store?.rooms(for: pairID) ?? [] },
                roomNamed: { name in store?.room(named: name, hostId: pairID) },
                windows: { store?.windows(for: pairID) ?? [] },
                panes: { store?.panes(for: pairID) ?? [] },
                paneState: { paneID in store?.paneState(for: paneID, hostId: pairID) },
                projects: { store?.projects(for: pairID) ?? [] },
                sendCommand: { commandType, paneId, timeout in
                    try await sendRawCommand(commandType, paneId: paneId, on: connection, timeout: timeout)
                },
                submitAgentResponse: { sessionId, pluginId, requestId, response in
                    await connection.submitAgentResponse(
                        sessionId: sessionId,
                        pluginId: pluginId,
                        requestId: requestId,
                        response: response
                    )
                },
                revealRemotePane: { [weak coordinator] paneID in
                    coordinator?.revealRemotePane(hostId: pairID, paneId: paneID)
                }
            )
            return await handle(
                request,
                transport: transport,
                peer: peer,
                authorizer: coordinator.makeCLICallerAuthorizer()
            )
        }

        package static func handleStreamingUpload(
            _ request: JSONRPCRequest,
            pairID: String,
            peer: PluginIngressPeer?,
            writer: APISocketStreamWriter,
            coordinator: AppCoordinator
        ) async {
            guard let pairedHost = coordinator.settings.pairedHosts.first(where: { $0.id == pairID }) else {
                _ = await writer.sendHandshake(.notFound(id: request.id, "Unknown paired Host '\(pairID)'. Run `ctrlx hosts list`."))
                await writer.finish(id: request.id, reason: "upload_failed")
                return
            }
            guard
                let connection = coordinator.viewerConnectionManager?.connection(for: pairID),
                connection.isHostConnected else {
                _ = await writer.sendHandshake(.init(
                    id: request.id,
                    error: .init(
                        code: "host_offline",
                        message: "Paired Host '\(pairedHost.displayName)' (\(pairID)) is offline. Run `ctrlx hosts reconnect \(pairID)` first."
                    )
                ))
                await writer.finish(id: request.id, reason: "upload_failed")
                return
            }
            let state = coordinator.remoteRoomStore?.latestSessionStateByHost[pairID]
            let authorizer = coordinator.makeCLICallerAuthorizer()
            do {
                try await authorizer.authorize(.operatorStandard, peer: peer)
                try requireCapability(state?.supportsFileUploads == true, "File uploads", hostName: pairedHost.displayName)
                let paneID = request.params["pane_id"]?.stringValue ?? ""
                await FilesCLIService.runStreamingUpload(
                    request: request,
                    writer: writer,
                    inspectDestination: { targetPath in
                        try await FilesCLIService.lookupDestination {
                            let resp = try await sendRawCommand(BrowseFiles(.info(path: targetPath)).commandType, paneId: paneID, on: connection, timeout: 30)
                            guard let fb = resp.fileBrowser else {
                                throw BridgeError(code: "remote_host_error", message: "Remote Host did not return file metadata.")
                            }
                            return fb
                        }
                    },
                    sendUpload: { operation in
                        let timeout: TimeInterval = if case .begin = operation {
                            30
                        } else {
                            60
                        }
                        let resp = try await sendRawCommand(BrowseFiles(.upload(operation)).commandType, paneId: paneID, on: connection, timeout: timeout)
                        return resp.fileBrowser ?? .uploaded(offset: 0, path: "")
                    }
                )
            } catch let bridgeError as BridgeError {
                _ = await writer.sendHandshake(.init(id: request.id, error: .init(code: bridgeError.code, message: bridgeError.message)))
                await writer.finish(id: request.id, reason: "upload_failed")
            } catch {
                await FilesCLIService.sendUploadFailureHandshake(id: request.id, error: error, writer: writer)
            }
        }

        package static func handle(
            _ request: JSONRPCRequest,
            transport: Transport,
            peer: PluginIngressPeer?,
            authorizer: CLICallerAuthorizer
        ) async -> JSONRPCResponse {
            guard let method = RemoteMethod(rawValue: request.method) else {
                return .init(
                    id: request.id,
                    error: .init(
                        code: "unsupported_on_remote_host",
                        message: "Method '\(request.method)' is not supported with --host."
                    )
                )
            }

            if method.delegatesToWorkflowService {
                guard method.isSupported(by: transport.state) else {
                    return .init(
                        id: request.id,
                        error: .init(
                            code: "unsupported_on_remote_host",
                            message: "Workflows (protocol v\(AgentWorkflowWire.version)) are not advertised by remote Host '\(transport.hostName)'. Update CtrlX on that Mac."
                        )
                    )
                }
                let performWorkflow: @MainActor (ManageAgentWorkflows, String) async throws -> AgentWorkflowResponse = { command, _ in
                    let resp = try await transport.sendCommand(command.commandType, "", 30)
                    guard let wf = resp.agentWorkflow else {
                        throw BridgeError(code: "remote_host_error", message: "Remote Host did not return workflow data.")
                    }
                    return wf
                }
                let resolveRemoteHostID: @MainActor () async throws -> UUID = {
                    if let hostID = transport.state?.workspaceIdentity?.hostID {
                        return hostID
                    }
                    let probe = try await performWorkflow(.init(.definitions(offset: 0)), "CLI")
                    return probe.hostID
                }
                var response = await WorkflowOperatorCLIService.handle(
                    request,
                    peer: peer,
                    authorizer: authorizer,
                    hostLabel: "\(transport.hostName) (\(transport.pairID))",
                    resolveHostID: resolveRemoteHostID,
                    perform: performWorkflow,
                    supportsStartAttachmentMerge: transport.state?.supportsWorkflowStartAttachmentMerge == true,
                    supportsStartNotifyOverride: transport.state?.supportsWorkflowStartNotify == true,
                    supportsDirectoryGuard: transport.state?.supportsWorkflowDirectoryGuard == true,
                    supportsRoomWorkflows: transport.state?.roomWorkflowProtocolVersion == AgentWorkflowWire.roomWorkflowVersion,
                    supportsWorkflowEnhancements: transport.state?.supportsWorkflowEnhancements == true,
                    supportsWorkflowAcceptance: transport.state?.supportsWorkflowAcceptance == true,
                    supportsRequiredStartRoomID: transport.state?.supportsRequiredStartRoomID == true,
                    supportsPresetMaxRounds: transport.state?.supportsPresetMaxRounds == true,
                    remoteHomeDirectory: transport.state?.homeDirectory
                )
                if var result = response.result {
                    result["host"] = .string(transport.pairID)
                    response = .init(id: response.id, result: result, stream: response.stream)
                }
                return response
            }

            if method.delegatesToScheduleService {
                guard method.isSupported(by: transport.state) else {
                    return .init(
                        id: request.id,
                        error: .init(
                            code: "unsupported_on_remote_host",
                            message: "Schedules (protocol v\(AgentScheduleWire.version)) are not advertised by remote Host '\(transport.hostName)'. Update CtrlX on that Mac."
                        )
                    )
                }
                let performSchedule: @MainActor (ManageAgentSchedules, AgentScheduleOwnerScope) async throws -> AgentScheduleResponse = { command, _ in
                    let resp = try await transport.sendCommand(command.commandType, "", 30)
                    guard let schedule = resp.agentSchedule else {
                        throw BridgeError(code: "remote_host_error", message: "Remote Host did not return schedule data.")
                    }
                    return schedule
                }
                let resolveRemoteHostID: @MainActor () async throws -> UUID = {
                    if let hostID = transport.state?.workspaceIdentity?.hostID {
                        return hostID
                    }
                    let probe = try await performSchedule(.init(.list), .operatorManaged)
                    return probe.hostID
                }
                var response = await AgentScheduleCLIService.handle(
                    request,
                    peer: peer,
                    authorizer: authorizer,
                    isRemoteHost: true,
                    resolveHostID: resolveRemoteHostID,
                    perform: performSchedule
                )
                if var result = response.result {
                    result["host"] = .string(transport.pairID)
                    response = .init(id: response.id, result: result, stream: response.stream)
                }
                return response
            }

            if method.delegatesToOrbiterService {
                guard method.isSupported(by: transport.state) else {
                    return .init(
                        id: request.id,
                        error: .init(
                            code: "unsupported_on_remote_host",
                            message: "Orbie/Orbiters (protocol v\(OrbieChatWire.version)) are not advertised by remote Host '\(transport.hostName)'. Update CtrlX on that Mac."
                        )
                    )
                }
                let performOrbie: @MainActor (ManageOrbieChat) async throws -> OrbieChatResponse = { command in
                    let resp = try await transport.sendCommand(command.commandType, "", 60)
                    guard let chat = resp.orbieChat else {
                        throw BridgeError(code: "remote_host_error", message: "Remote Host did not return Orbie data.")
                    }
                    return chat
                }
                let resolveRemoteHostID: @MainActor () async throws -> UUID = {
                    if let hostID = transport.state?.workspaceIdentity?.hostID {
                        return hostID
                    }
                    let probe = try await performOrbie(.init(.orbiterDirectory(offset: 0)))
                    return probe.hostID
                }
                var response = await OrbiterCLIService.handle(
                    request,
                    peer: peer,
                    authorizer: authorizer,
                    resolveHostID: resolveRemoteHostID,
                    perform: performOrbie
                )
                if var result = response.result {
                    result["host"] = .string(transport.pairID)
                    response = .init(id: response.id, result: result, stream: response.stream)
                }
                return response
            }

            do {
                if !method.isReadOnly {
                    try await authorizer.authorize(.operatorStandard, peer: peer)
                }
                var result = try await forward(
                    method,
                    params: request.params,
                    transport: transport,
                    peer: peer,
                    authorizer: authorizer
                )
                result["host"] = .string(transport.pairID)
                return .init(id: request.id, result: result)
            } catch let error as CLICallerAuthorizationError {
                return .init(id: request.id, error: .init(code: error.code, message: error.message))
            } catch let error as BridgeError {
                return .init(id: request.id, error: .init(code: error.code, message: error.message))
            } catch let error as APIError {
                let code = switch error {
                case .notFound: "not_found"
                case .invalidParams: "invalid_params"
                }
                return .init(id: request.id, error: .init(code: code, message: error.localizedDescription))
            } catch {
                return .init(id: request.id, error: .init(code: "remote_host_error", message: error.localizedDescription))
            }
        }

        package struct BridgeError: Error, LocalizedError, Sendable {
            package let code: String
            package let message: String

            package var errorDescription: String? {
                message
            }
        }

        // MARK: - Exhaustive Remote Dispatch

        private static func forward(
            _ method: RemoteMethod,
            params p: [String: JSONValue],
            transport: Transport,
            peer: PluginIngressPeer?,
            authorizer: CLICallerAuthorizer
        ) async throws -> [String: JSONValue] {
            let state = transport.state
            let hostName = transport.hostName
            let pairID = transport.pairID

            func send<C: CommandSpec>(_ spec: C, paneId: String = "", timeout: TimeInterval = 20) async throws -> CommandResponseMessage where C.Response == CommandResponseMessage {
                try await transport.sendCommand(spec.commandType, paneId, timeout)
            }

            switch method {
            case .systemCapabilities:
                return ["methods": .array(capabilities(for: state).map(JSONValue.string))]

            case .sessionList:
                let list: [JSONValue] = transport.rooms().map { room in
                    .object([
                        "id": .string(room.sessionName),
                        "name": .string(room.sessionName),
                        "window_count": .int(room.windows.count),
                        "is_attached": .bool(true),
                    ])
                }
                return ["sessions": .array(list)]

            case .windowList:
                let sessionFilter = p["session_id"]?.stringValue
                let windows = transport.windows().filter {
                    sessionFilter == nil || $0.sessionName == sessionFilter
                }
                return ["windows": .array(windows.map { w in
                    .object([
                        "id": .string(w.id),
                        "index": .int(w.windowIndex),
                        "name": .string(w.windowName),
                        "pane_count": .int(w.panes.count),
                        "is_active": .bool(w.isWindowActive),
                        "session_id": .string(w.sessionName),
                    ])
                })]

            case .paneList:
                let windowFilter = p["window_id"]?.stringValue
                let paneFilter = p["pane_id"]?.stringValue
                let panes = transport.panes().filter { pane in
                    guard !pane.sessionName.isEmpty else { return false }
                    if let windowFilter {
                        return matchesWindow(pane, windowID: windowFilter)
                    }
                    if let paneFilter {
                        return pane.paneId == paneFilter
                    }
                    return true
                }
                return ["panes": .array(panes.map { pane in
                    .object([
                        "id": .string(pane.paneId),
                        "index": .int(pane.paneIndex),
                        "is_active": .bool(pane.isActive),
                        "command": pane.command.map(JSONValue.string) ?? .null,
                        "cwd": pane.currentPath.map(JSONValue.string) ?? .null,
                        "width": .int(pane.width),
                        "height": .int(pane.height),
                        "window_id": .string(pane.windowId),
                        "has_agent_session": .bool(pane.agentSession != nil),
                        "plugin_id": pane.agentSession.map { .string($0.pluginID) } ?? .null,
                        "agent_state": APIPaneInfo.cliStateName(for: pane.agentSession).map(JSONValue.string) ?? .null,
                        "conversation_id": pane.effectiveControlConversationID.map(JSONValue.string) ?? .null,
                        "yolo_mode": .bool(pane.yoloMode),
                        "has_open_form": .bool(pane.agentSession?.state.openForm != nil),
                    ])
                })]

            case .projectList:
                return ["projects": .array(transport.projects().map { APIProjectInfo($0).toJSONValue() }.map(JSONValue.object))]

            case .projectStart:
                guard let path = p["path"]?.stringValue, !path.isEmpty else {
                    throw APIError.invalidParams("path is required.")
                }
                let pluginID = p["plugin_id"]?.stringValue ?? AgentLaunchDefaults.pluginID
                let providerID = p["provider_id"]?.stringValue
                let windowName = p["name"]?.stringValue
                let worktree = try AppCoordinator.parseWorktreeParam(p["worktree"])
                let extraArgs: [String]? = if case let .array(arr) = p["args"] ?? p["extra_args"] {
                    arr.compactMap(\.stringValue)
                } else {
                    nil
                }
                let hasExtendedArgs = (windowName?.isEmpty == false) || (extraArgs?.isEmpty == false)
                if let roomName = p["room"]?.stringValue, !roomName.isEmpty {
                    try requireCapability(state?.supportsAgentWindowLaunch == true, "Agent window launch", hostName: hostName)
                    if worktree != nil || hasExtendedArgs {
                        try requireCapability(state?.supportsExtendedRemoteLaunch == true, "Extended remote window launch (worktree/name/args)", hostName: hostName)
                    }
                    if transport.hasReceivedState(), transport.roomNamed(roomName) == nil {
                        throw APIError.notFound("Room '\(roomName)' not found on remote Host '\(hostName)'.")
                    }
                    let spec = CreateTmuxWindow(
                        sessionName: roomName,
                        workingDirectory: path,
                        pluginID: pluginID,
                        providerID: providerID,
                        windowName: windowName,
                        worktree: worktree,
                        extraArgs: extraArgs?.isEmpty == false ? extraArgs : nil
                    )
                    let resp = try await send(spec, timeout: 60)
                    let resolvedPane = resp.paneId.flatMap { transport.paneState($0) }
                    let winID = resp.windowId ?? resolvedPane?.windowId
                    return [
                        "id": .string(resp.sessionName ?? roomName),
                        "name": .string(resp.sessionName ?? roomName),
                        "window_id": winID.map(JSONValue.string) ?? .null,
                        "window_name": (resp.windowName ?? resolvedPane?.windowName ?? windowName).map(JSONValue.string) ?? .null,
                        "pane_id": resp.paneId.map(JSONValue.string) ?? .null,
                        "created": .bool(false),
                    ]
                }
                if worktree != nil {
                    try requireCapability(state?.supportsSessionWorktrees == true, "Session worktrees", hostName: hostName)
                }
                if hasExtendedArgs {
                    try requireCapability(state?.supportsExtendedRemoteLaunch == true, "Extended remote room launch (name/args)", hostName: hostName)
                }
                let baseName = URL(fileURLWithPath: path).lastPathComponent
                let spec = CreateTmuxSession(
                    sessionName: baseName.isEmpty ? "project" : baseName,
                    width: 200,
                    height: 50,
                    workingDirectory: path,
                    pluginID: pluginID,
                    requireAgentLaunch: true,
                    worktree: worktree,
                    providerID: providerID,
                    windowName: windowName,
                    extraArgs: extraArgs?.isEmpty == false ? extraArgs : nil,
                    reuseDirectorySession: true
                )
                let resp = try await send(spec, timeout: 60)
                let resolvedName = resp.sessionName ?? resp.paneId.flatMap { transport.paneState($0)?.sessionName } ?? spec.sessionName
                return [
                    "id": .string(resolvedName),
                    "name": .string(resolvedName),
                    "pane_id": resp.paneId.map(JSONValue.string) ?? .null,
                    "created": .bool(resp.sessionCreated ?? true),
                ]

            case .hostDashboard:
                try requireCapability(state?.supportsDashboard == true, "Dashboard", hostName: hostName)
                let resp = try await send(ReadDashboard(), timeout: 30)
                guard let snapshot = resp.dashboard else {
                    throw BridgeError(code: "remote_host_error", message: "Remote Host did not return dashboard data.")
                }
                return try encodeJSONObject(snapshot)

            case .sessionCreate:
                let requestedName = p["name"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
                let ifMissing = p["if_missing"]?.boolValue == true
                let hostSupportsIfMissing = state?.supportsSessionCreateIfMissing == true
                if ifMissing {
                    // Require atomic Host-side create-or-reuse so stale Viewer snapshots
                    // or unnormalized names can never race into duplicate `-2` rooms (R08).
                    try requireCapability(hostSupportsIfMissing, "Atomic room reuse (--if-missing)", hostName: hostName)
                }
                let worktree = try AppCoordinator.parseWorktreeParam(p["worktree"])
                if worktree != nil {
                    try requireCapability(state?.supportsSessionWorktrees == true, "Session worktrees", hostName: hostName)
                }
                if p["pinned"] != nil {
                    try requireCapability(state?.supportsSessionPinning == true, "Session pinning", hostName: hostName)
                }
                let explicitPlugin = p["plugin_id"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
                let providerID = p["provider_id"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
                let requireAgent = p["require_agent"]?.boolValue == true
                    || (explicitPlugin?.isEmpty == false)
                    || worktree != nil
                    || (providerID?.isEmpty == false)
                let baseName = (requestedName?.isEmpty == false ? requestedName! : "main")
                let spec = CreateTmuxSession(
                    sessionName: baseName,
                    width: 200,
                    height: 50,
                    workingDirectory: p["path"]?.stringValue,
                    pluginID: (explicitPlugin?.isEmpty == false ? explicitPlugin! : AgentLaunchDefaults.pluginID),
                    requireAgentLaunch: requireAgent,
                    worktree: worktree,
                    providerID: providerID?.isEmpty == false ? providerID : nil,
                    ifMissing: (ifMissing && hostSupportsIfMissing) ? true : nil
                )
                let resp = try await send(spec, timeout: 60)
                let wasCreated = resp.sessionCreated ?? true
                let sessionName = resp.sessionName ?? resp.paneId.flatMap { transport.paneState($0)?.sessionName } ?? baseName
                if wasCreated {
                    if let title = p["title"]?.stringValue, !title.isEmpty {
                        _ = try await send(SetSessionDescription(sessionName: sessionName, description: title))
                    }
                    if let rawColor = p["color"]?.stringValue, !rawColor.isEmpty {
                        guard let parsed = RoomColor.parse(rawColor) else {
                            throw APIError.invalidParams("Unknown room color '\(rawColor)'.")
                        }
                        _ = try await send(SetSessionColor(sessionName: sessionName, color: parsed))
                    }
                    if let emoji = p["emoji"]?.stringValue, !emoji.isEmpty {
                        _ = try await send(SetSessionEmoji(sessionName: sessionName, emoji: emoji))
                    }
                    if let pinned = p["pinned"]?.boolValue {
                        _ = try await send(SetSessionPinned(sessionName: sessionName, pinned: pinned))
                    }
                }
                let windowCount = transport.roomNamed(sessionName)?.windows.count ?? 1
                return [
                    "id": .string(sessionName),
                    "name": .string(sessionName),
                    "window_count": .int(max(windowCount, 1)),
                    "is_attached": .bool(!wasCreated),
                    "created": .bool(wasCreated),
                    "pane_id": resp.paneId.map(JSONValue.string) ?? .null,
                ]

            case .sessionSelect:
                try requireCapability(state?.supportsRemoteSessionSelect == true, "Remote room selection", hostName: hostName)
                guard let session = p["session_id"]?.stringValue, !session.isEmpty else {
                    throw APIError.invalidParams("session_id is required.")
                }
                let resp = try await send(SelectTmuxSession(sessionName: session))
                if let paneID = resp.paneId ?? transport.roomNamed(session)?.windows.first?.activePane?.paneId {
                    transport.revealRemotePane?(paneID)
                }
                return [
                    "ok": .bool(true),
                    "session_id": .string(resp.sessionName ?? session),
                    "pane_id": resp.paneId.map(JSONValue.string) ?? .null,
                ]

            case .sessionRename:
                guard let from = p["session_id"]?.stringValue, let to = p["new_name"]?.stringValue else {
                    throw APIError.invalidParams("session_id and new_name are required.")
                }
                _ = try await send(RenameTmuxSession(sessionName: from, newName: to))
                return ["renamed": .bool(true), "from": .string(from), "to": .string(to)]

            case .sessionClose:
                guard let session = p["session_id"]?.stringValue else { throw APIError.invalidParams("session_id is required.") }
                _ = try await send(KillTmuxSession(sessionName: session))
                return ["ok": .bool(true)]

            case .sessionSetTitle:
                let session = try resolveRemoteSessionName(from: p, transport: transport)
                let title = p["title"]?.stringValue
                _ = try await send(SetSessionDescription(sessionName: session, description: title?.isEmpty == true ? nil : title))
                return ["ok": .bool(true)]

            case .sessionSetColor:
                let session = try resolveRemoteSessionName(from: p, transport: transport)
                let color = p["color"]?.stringValue.flatMap { $0.isEmpty ? nil : RoomColor.parse($0) }
                _ = try await send(SetSessionColor(sessionName: session, color: color))
                return ["ok": .bool(true)]

            case .sessionSetEmoji:
                let session = try resolveRemoteSessionName(from: p, transport: transport)
                let emoji = p["emoji"]?.stringValue
                _ = try await send(SetSessionEmoji(sessionName: session, emoji: emoji?.isEmpty == true ? nil : emoji))
                return ["ok": .bool(true)]

            case .sessionSetPinned:
                try requireCapability(state?.supportsSessionPinning == true, "Session pinning", hostName: hostName)
                let session = try resolveRemoteSessionName(from: p, transport: transport)
                guard let pinned = p["pinned"]?.boolValue else {
                    throw APIError.invalidParams("pinned is required.")
                }
                _ = try await send(SetSessionPinned(sessionName: session, pinned: pinned))
                return ["ok": .bool(true)]

            case .sessionSetState:
                let session = try resolveRemoteSessionName(from: p, transport: transport)
                guard
                    let raw = p["state"]?.stringValue,
                    let parsed = CLIRoomState.parse(raw) else {
                    throw APIError.invalidParams("valid state is required.")
                }
                let value: CLIRoomState? = switch parsed {
                case let .set(v): v
                case .clear: nil
                }
                _ = try await send(SetSessionState(sessionName: session, state: value))
                return ["ok": .bool(true)]

            case .windowCreate:
                let session = try resolveRemoteSessionName(from: p, transport: transport)
                let pluginID = p["plugin_id"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
                let providerID = p["provider_id"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
                let windowName = p["name"]?.stringValue
                let worktree = try AppCoordinator.parseWorktreeParam(p["worktree"])
                let extraArgs: [String]? = if case let .array(arr) = p["args"] ?? p["extra_args"] {
                    arr.compactMap(\.stringValue)
                } else {
                    nil
                }
                let hasExplicitPlugin = pluginID?.isEmpty == false
                let hasProvider = providerID?.isEmpty == false
                let requestsAgentLaunch = hasExplicitPlugin || hasProvider || worktree != nil
                if requestsAgentLaunch {
                    try requireCapability(state?.supportsAgentWindowLaunch == true, "Agent window launch", hostName: hostName)
                }
                let hasProviderOnly = !hasExplicitPlugin && hasProvider
                if hasProviderOnly || (windowName?.isEmpty == false) || worktree != nil || (extraArgs?.isEmpty == false) {
                    // Older Hosts with `supportsAgentWindowLaunch` ignore `providerID` when
                    // `pluginID == nil` and silently open a plain shell (R41). Gate provider-only
                    // launch alongside worktree/name/args on `supportsExtendedRemoteLaunch`.
                    try requireCapability(state?.supportsExtendedRemoteLaunch == true, "Extended remote window launch (provider-only/name/worktree/args)", hostName: hostName)
                }
                let workingDir: String? = if let explicitDir = p["path"]?.stringValue, !explicitDir.isEmpty {
                    explicitDir
                } else if requestsAgentLaunch, state?.supportsExtendedRemoteLaunch != true, let home = state?.homeDirectory, !home.isEmpty {
                    home
                } else {
                    nil
                }
                let spec = CreateTmuxWindow(
                    sessionName: session,
                    workingDirectory: workingDir,
                    pluginID: hasExplicitPlugin ? pluginID : nil,
                    providerID: hasProvider ? providerID : nil,
                    resourceSessionID: p["resource_session_id"]?.stringValue.flatMap(UUID.init(uuidString:)),
                    windowName: windowName,
                    worktree: worktree,
                    extraArgs: extraArgs?.isEmpty == false ? extraArgs : nil
                )
                let resp = try await send(spec, timeout: 60)
                let resolvedPane = resp.paneId.flatMap { transport.paneState($0) }
                let resolvedWindowID = resp.windowId ?? resolvedPane?.windowId
                let resolvedTmuxWindowID = resp.tmuxWindowId ?? resolvedPane?.tmuxWindowId
                let resolvedName = resp.windowName ?? resolvedPane?.windowName ?? windowName
                let resolvedIndex = resp.windowIndex ?? resolvedPane?.windowIndex
                let resolvedSession = resp.sessionName ?? resolvedPane?.sessionName ?? session
                return [
                    "id": (resolvedWindowID ?? resolvedTmuxWindowID).map(JSONValue.string) ?? .null,
                    "window_id": resolvedWindowID.map(JSONValue.string) ?? .null,
                    "tmux_window_id": resolvedTmuxWindowID.map(JSONValue.string) ?? .null,
                    "name": resolvedName.map(JSONValue.string) ?? .null,
                    "index": resolvedIndex.map(JSONValue.int) ?? .null,
                    "session_id": .string(resolvedSession),
                    "pane_id": resp.paneId.map(JSONValue.string) ?? .null,
                    "ok": .bool(true),
                ]

            case .windowSelect:
                guard let win = p["window_id"]?.stringValue else { throw APIError.invalidParams("window_id is required.") }
                _ = try await send(SelectTmuxWindow(), paneId: win)
                return ["ok": .bool(true)]

            case .windowClose:
                guard let win = p["window_id"]?.stringValue else { throw APIError.invalidParams("window_id is required.") }
                _ = try await send(KillTmuxWindow(windowId: win), paneId: win)
                return ["ok": .bool(true)]

            case .windowSetName:
                guard let win = p["window_id"]?.stringValue, let name = p["name"]?.stringValue else {
                    throw APIError.invalidParams("window_id and name are required.")
                }
                let syncAgent = p["sync_agent"]?.boolValue == true
                var target: AgentSessionControlTarget?
                if syncAgent {
                    try requireCapability((state?.agentControlProtocolVersion ?? 0) >= 2, "Control-plane Agent title sync", hostName: hostName)
                    let windowPanes = transport.panes().filter { matchesWindow($0, windowID: win) }
                    let expectedConversation = p["expected_conversation_id"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
                    let expectedRuntime = p["expected_runtime_id"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
                    let matchedPane: PaneState? = if let expectedConversation, !expectedConversation.isEmpty {
                        windowPanes.first { $0.agentControlTarget?.conversationID == expectedConversation || $0.effectiveControlConversationID == expectedConversation }
                            ?? windowPanes.first(where: \.isActive)
                            ?? windowPanes.first
                    } else {
                        windowPanes.first(where: \.isActive) ?? windowPanes.first
                    }
                    if let pane = matchedPane, let workspace = pane.workspaceIdentity {
                        if let expectedConversation, !expectedConversation.isEmpty {
                            let pluginID = p["plugin_id"]?.stringValue
                                ?? pane.agentControlTarget?.pluginID
                                ?? pane.agentSession?.pluginID
                            let runtimeID: String? = if let expectedRuntime, !expectedRuntime.isEmpty {
                                expectedRuntime
                            } else if pane.agentControlTarget?.conversationID == expectedConversation {
                                pane.agentControlTarget?.runtimeID
                            } else {
                                pane.agentControlTarget?.runtimeID ?? pane.agentSession?.processRuntimeID
                            }
                            if let pluginID, let runtimeID, !runtimeID.isEmpty {
                                target = AgentSessionControlTarget(
                                    workspacePane: workspace,
                                    pluginID: pluginID,
                                    runtimeID: runtimeID,
                                    conversationID: expectedConversation
                                )
                            }
                        } else if let expectedRuntime, !expectedRuntime.isEmpty, let cached = pane.agentControlTarget {
                            target = AgentSessionControlTarget(
                                workspacePane: workspace,
                                pluginID: cached.pluginID,
                                runtimeID: expectedRuntime,
                                conversationID: cached.conversationID
                            )
                        } else {
                            target = pane.agentControlTarget
                        }
                    }
                }
                let resp = try await send(SetWindowName(windowId: win, name: name, expectedAgentTarget: target), paneId: win, timeout: 30)
                var out: [String: JSONValue] = ["ok": .bool(true), "renamed": .bool(true)]
                if let feedback = resp.agentSessionRenameFeedback {
                    out["agent_sync"] = .object(AgentControlCLIService.encodeRenameFeedback(feedback))
                } else if syncAgent, target == nil {
                    out["agent_sync"] = .object([
                        "outcome": .string(AgentSessionRenameFeedback.Outcome.notSent.rawValue),
                        "message": .string("Tab renamed. No verified Agent conversation was found in this window."),
                        "can_retry": .bool(false),
                    ])
                }
                return out

            case .windowMoveToRoom:
                try requireCapability(state?.agentTabMoves != nil, "Move Agent tab", hostName: hostName)
                guard let windowID = p["window_id"]?.stringValue, !windowID.isEmpty else {
                    throw APIError.invalidParams("window_id is required.")
                }
                let windowPanes = transport.panes().filter { matchesWindow($0, windowID: windowID) }
                guard
                    let pane = windowPanes.first(where: \.isActive) ?? windowPanes.first,
                    let source = pane.workspaceIdentity,
                    let remoteHostID = state?.workspaceIdentity?.hostID else {
                    throw APIError.notFound("Remote window '\(windowID)' identity is unavailable.")
                }
                let destination: MoveAgentTab.Destination
                if let newRoom = p["new_room"]?.stringValue, !newRoom.isEmpty {
                    destination = .newRoom(newRoom)
                } else if let toRoom = p["to_room"]?.stringValue, !toRoom.isEmpty {
                    let resolvedUUID = try resolveRemoteRoomUUID(toRoom, transport: transport)
                    destination = .room(resolvedUUID)
                } else {
                    throw APIError.invalidParams("Specify either to_room or new_room.")
                }
                let req = MoveAgentTab(hostID: remoteHostID, paneID: pane.paneId, source: source, destination: destination)
                _ = try await send(req, paneId: pane.paneId, timeout: 30)
                return ["moved": .bool(true), "pane_id": .string(pane.paneId)]

            case .windowReorder:
                guard let session = p["session_id"]?.stringValue, case let .array(arr) = p["window_ids"] else {
                    throw APIError.invalidParams("session_id and window_ids are required.")
                }
                _ = try await send(MoveTmuxWindows(sessionName: session, windowIds: arr.compactMap(\.stringValue)))
                return ["reordered": .bool(true)]

            case .paneCapture:
                try requireCapability(state?.supportsRemotePaneCapture == true, "Remote pane capture", hostName: hostName)
                guard let paneID = p["pane_id"]?.stringValue, !paneID.isEmpty else {
                    throw APIError.invalidParams("--pane is required for remote Host.")
                }
                let scrollback = p["scrollback"]?.boolValue == true
                let resp = try await send(CaptureTmuxPane(scrollback: scrollback), paneId: paneID, timeout: 30)
                var result: [String: JSONValue] = [
                    "pane_id": .string(paneID),
                    "content": .string(resp.capturedText ?? ""),
                ]
                if let truncated = resp.capturedTruncated {
                    result["truncated"] = .bool(truncated)
                }
                return result

            case .paneSplit:
                guard let paneID = p["pane_id"]?.stringValue else { throw APIError.invalidParams("--pane is required for remote Host.") }
                let dir: SplitDirection = (p["direction"]?.stringValue == "down" || p["direction"]?.stringValue == "up" || p["direction"]?.stringValue == "vertical") ? .vertical : .horizontal
                let sizeFraction = p["size_fraction"]?.doubleValue
                if sizeFraction != nil {
                    try requireCapability(state?.supportsPaneSplitSizing == true, "Pane split sizing", hostName: hostName)
                }
                let resp = try await send(SplitTmuxPane(direction: dir, sizeFraction: sizeFraction), paneId: paneID)
                return ["id": resp.paneId.map(JSONValue.string) ?? .null, "ok": .bool(true)]

            case .paneSelect:
                guard let paneID = p["pane_id"]?.stringValue else { throw APIError.invalidParams("pane_id is required.") }
                _ = try await send(SelectTmuxPane(), paneId: paneID)
                return ["ok": .bool(true)]

            case .paneResize:
                try requireCapability(state?.supportsTerminalFit == true, "Pane resize", hostName: hostName)
                guard let paneID = p["pane_id"]?.stringValue, let w = p["width"]?.intValue, let h = p["height"]?.intValue else {
                    throw APIError.invalidParams("--pane, width, and height are required.")
                }
                _ = try await send(ResizeTmuxPane(width: w, height: h, userInitiated: true), paneId: paneID)
                return ["ok": .bool(true)]

            case .paneProcesses:
                let explicitWindow = p["window_id"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
                let explicitPane = p["pane_id"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
                if explicitWindow?.isEmpty == false, explicitPane?.isEmpty == false {
                    throw APIError.invalidParams("Specify either --window or --pane, not both.")
                }
                let targetWindowID: String
                let targetPaneID: String
                if let explicitWindow, !explicitWindow.isEmpty {
                    targetWindowID = explicitWindow
                    targetPaneID = transport.panes().first(where: { matchesWindow($0, windowID: explicitWindow) })?.paneId ?? ""
                } else if let explicitPane, !explicitPane.isEmpty {
                    guard let pane = transport.paneState(explicitPane), !pane.sessionName.isEmpty else {
                        throw APIError.notFound("Remote pane '\(explicitPane)' not found in cached state.")
                    }
                    targetWindowID = pane.windowId
                    targetPaneID = pane.paneId
                } else {
                    throw APIError.invalidParams("Specify --window or --pane for remote Host.")
                }
                let resp = try await send(CheckRunningProcesses(target: .window(targetWindowID)), paneId: targetPaneID)
                return try ["window_id": .string(targetWindowID), "processes": JSONValue(encoding: resp.runningProcesses ?? [])]

            case .roomTabLayout:
                guard let requestValue = p["request"] else {
                    throw APIError.invalidParams("request EditRoomTabLayout JSON object is required.")
                }
                let editRequest = try requestValue.decode(EditRoomTabLayout.self)
                _ = try await send(editRequest, timeout: 30)
                return ["updated": .bool(true)]

            case .roomWorkbenchLayout:
                guard let sessionName = p["session_id"]?.stringValue, !sessionName.isEmpty else {
                    throw APIError.invalidParams("session_id is required.")
                }
                let clear = p["clear"]?.boolValue == true
                if clear {
                    let existing = state?.sharedTerminalLayouts?[sessionName]
                    let spec = SetSharedTerminalLayout(
                        sessionName: sessionName,
                        leftWindowId: existing?.leftWindowId ?? "",
                        rightWindowIds: [],
                        selectedRightWindowId: nil,
                        splitRatio: 0.5,
                        removedRightWindowIds: existing?.rightWindowIds.isEmpty == false ? existing?.rightWindowIds : nil,
                        includeCommittedLayout: true
                    )
                    _ = try await send(spec, timeout: 30)
                    return ["cleared": .bool(true)]
                }
                guard let left = p["left_window_id"]?.stringValue, !left.isEmpty else {
                    throw APIError.invalidParams("left_window_id is required when setting split layout.")
                }
                let right: [String] = if case let .array(arr) = p["right_window_ids"] {
                    arr.compactMap(\.stringValue)
                } else {
                    []
                }
                let ratio = p["split_ratio"]?.doubleValue ?? 0.5
                let spec = SetSharedTerminalLayout(
                    sessionName: sessionName,
                    leftWindowId: left,
                    rightWindowIds: right,
                    selectedRightWindowId: right.first,
                    splitRatio: ratio,
                    includeCommittedLayout: true
                )
                _ = try await send(spec, timeout: 30)
                return ["updated": .bool(true)]

            case .inputPaste:
                try requireCapability(state?.supportsTerminalPaste == true, "Terminal paste", hostName: hostName)
                guard let paneID = p["pane_id"]?.stringValue, let text = p["text"]?.stringValue else {
                    throw APIError.invalidParams("--pane and text are required.")
                }
                _ = try await send(PasteTerminalText(text: text), paneId: paneID)
                return ["ok": .bool(true)]

            case .inputSendText:
                guard let paneID = p["pane_id"]?.stringValue, let text = p["text"]?.stringValue else {
                    throw APIError.invalidParams("--pane and text are required.")
                }
                var keys: [TmuxKey] = [.text(text)]
                if p["enter"]?.boolValue == true {
                    keys.append(.enter)
                }
                _ = try await send(SendKeystroke(keys), paneId: paneID)
                return ["ok": .bool(true)]

            case .inputSendKey:
                guard let paneID = p["pane_id"]?.stringValue, let key = p["key"]?.stringValue else {
                    throw APIError.invalidParams("--pane and key are required.")
                }
                let mapped = try Self.mapTmuxKey(key)
                _ = try await send(SendKeystroke([mapped]), paneId: paneID)
                return ["ok": .bool(true)]

            case .inputSendRaw:
                guard
                    let paneID = p["pane_id"]?.stringValue, let hex = p["hex"]?.stringValue,
                    let bytes = decodeHex(hex) else {
                    throw APIError.invalidParams("--pane and valid hex are required.")
                }
                _ = try await send(SendRawInput(data: bytes), paneId: paneID)
                return ["ok": .bool(true), "bytes": .int(bytes.count)]

            case .inputDropFiles:
                try requireCapability(state?.supportsTerminalPaste == true, "Terminal paste", hostName: hostName)
                guard
                    let paneID = p["pane_id"]?.stringValue, !paneID.isEmpty,
                    case let .array(rawPaths) = p["paths"] else {
                    throw APIError.invalidParams("--pane and paths array are required.")
                }
                let paths = rawPaths.compactMap(\.stringValue)
                guard !paths.isEmpty else { throw APIError.invalidParams("paths must not be empty.") }
                // Paths belong to the target Host (matching local `drop-files` semantics);
                // quote and bracketed-paste them on the remote Host without reading local files (R37).
                let quoted = paths.map(\.posixSingleQuoted).joined(separator: " ")
                _ = try await send(PasteTerminalText(text: quoted), paneId: paneID, timeout: 30)
                return ["ok": .bool(true), "pane_id": .string(paneID), "count": .int(paths.count)]

            case .agentInspect:
                guard
                    let paneID = p["pane_id"]?.stringValue,
                    let pane = transport.paneState(paneID) else {
                    throw APIError.notFound("Remote pane not found. Specify --pane from `ctrlx list-panes --host \(pairID)`.")
                }
                let workflowJSON: JSONValue = if let wf = pane.workflow {
                    .object([
                        "host_id": .string(wf.hostID.uuidString),
                        "run_id": .string(wf.runID.uuidString),
                        "name": .string(wf.name),
                        "status": .string(wf.status.rawValue),
                        "round": .int(wf.round),
                        "node_name": wf.nodeName.map(JSONValue.string) ?? .null,
                        "issue": wf.issue.map(JSONValue.string) ?? .null,
                        "blocks_input": .bool(!wf.status.isTerminal),
                    ])
                } else {
                    .null
                }
                let shortcutsJSON: JSONValue = if let winUUID = pane.workspaceIdentity?.windowID, let prefs = state?.agentModelShortcuts?[winUUID] {
                    .object([
                        "hidden_models": .array(prefs.hidden.models.sorted().map(JSONValue.string)),
                        "hidden_efforts": .array(prefs.hidden.efforts.sorted().map(JSONValue.string)),
                        "revision": prefs.revision.map { .int(Int($0)) } ?? .null,
                    ])
                } else {
                    .null
                }
                return [
                    "pane_id": .string(pane.paneId),
                    "window_id": .string(pane.windowId),
                    "room": .string(pane.sessionName),
                    "plugin_id": pane.agentSession.map { .string($0.pluginID) } ?? .null,
                    "agent_state": APIPaneInfo.cliStateName(for: pane.agentSession).map(JSONValue.string) ?? .null,
                    "runtime_id": pane.agentSession?.processRuntimeID.map(JSONValue.string) ?? .null,
                    "effective_conversation_id": pane.effectiveControlConversationID.map(JSONValue.string) ?? .null,
                    "control_target": pane.agentControlTarget.map(APIPaneInfo.encodeControlTarget) ?? .null,
                    "yolo_mode": .bool(pane.yoloMode),
                    "permission_mode": pane.permissionMode.map(JSONValue.string) ?? .null,
                    "workflow": workflowJSON,
                    "model_shortcuts": shortcutsJSON,
                    "has_open_form": .bool(pane.agentSession?.state.openForm != nil),
                ]

            case .agentModelList:
                try requireCapability(state?.supportsAgentModelControls == true, "Agent model controls", hostName: hostName)
                guard
                    let paneID = p["pane_id"]?.stringValue,
                    let pane = transport.paneState(paneID),
                    let identity = pane.workspaceIdentity else {
                    throw APIError.notFound("Remote pane identity unavailable.")
                }
                let resp = try await send(AgentModelControls(workspacePane: identity, refresh: p["refresh"]?.boolValue == true), paneId: paneID, timeout: 30)
                guard let snapshot = resp.agentModels else {
                    throw BridgeError(code: "remote_host_error", message: "Remote Host did not return model snapshot.")
                }
                return try AgentControlCLIService.encodeModelSnapshot(snapshot, paneID: paneID)

            case .agentModelSet:
                try requireCapability(
                    state?.supportsAgentModelControls == true && (state?.agentControlProtocolVersion ?? 0) >= 2,
                    "Control-plane v2 Agent model switching",
                    hostName: hostName
                )
                guard
                    let paneID = p["pane_id"]?.stringValue,
                    let pane = transport.paneState(paneID),
                    let identity = pane.workspaceIdentity,
                    let model = p["model"]?.stringValue, !model.isEmpty,
                    let expectedConv = p["expected_conversation_id"]?.stringValue, !expectedConv.isEmpty else {
                    throw APIError.invalidParams("--pane, model, and expected_conversation_id are required.")
                }
                let explicitRuntime = (p["expected_runtime_id"]?.stringValue ?? p["runtime_id"]?.stringValue)?
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                let runtimeID: String
                if let explicitRuntime, !explicitRuntime.isEmpty {
                    // Explicit caller runtime passes verbatim so a restarted process fails closed.
                    runtimeID = explicitRuntime
                } else if let target = pane.agentControlTarget, target.conversationID == expectedConv, !target.runtimeID.isEmpty {
                    runtimeID = target.runtimeID
                } else if pane.effectiveControlConversationID == expectedConv, let processRuntime = pane.agentSession?.processRuntimeID, !processRuntime.isEmpty {
                    runtimeID = processRuntime
                } else {
                    throw BridgeError(code: "stale_conversation", message: "The active conversation changed. Reopen its model controls.")
                }
                let expectedSel: AgentModelSelection? = if let em = p["expected_model"]?.stringValue, !em.isEmpty {
                    AgentModelSelection(model: em, effort: p["expected_effort"]?.stringValue)
                } else {
                    nil
                }
                let spec = AgentModelControls(
                    workspacePane: identity,
                    runtimeID: runtimeID,
                    selection: AgentModelSelection(model: model, effort: p["effort"]?.stringValue),
                    expectedSelection: expectedSel,
                    expectedConversationID: expectedConv
                )
                let resp = try await send(spec, paneId: paneID, timeout: 30)
                if let snapshot = resp.agentModels {
                    return try AgentControlCLIService.encodeModelSnapshot(snapshot, paneID: paneID)
                }
                return ["ok": .bool(true)]

            case .agentModelShortcuts:
                try requireCapability(
                    state?.supportsAgentModelControls == true && state?.agentModelShortcuts != nil,
                    "Agent model shortcuts",
                    hostName: hostName
                )
                guard
                    let paneID = p["pane_id"]?.stringValue,
                    let pane = transport.paneState(paneID),
                    let identity = pane.workspaceIdentity else {
                    throw APIError.notFound("Remote pane identity unavailable.")
                }
                let hiddenModels = Set(arrayOfStrings(p["hidden_models"]) ?? [])
                let hiddenEfforts = Set(arrayOfStrings(p["hidden_efforts"]) ?? [])
                let spec = SetAgentModelShortcuts(
                    pane: identity,
                    hidden: AgentModelShortcuts(models: hiddenModels, efforts: hiddenEfforts)
                )
                let resp = try await send(spec, paneId: paneID, timeout: 20)
                if let prefs = resp.agentModelShortcutPreferences {
                    return [
                        "pane_id": .string(paneID),
                        "hidden_models": .array(prefs.hidden.models.sorted().map(JSONValue.string)),
                        "hidden_efforts": .array(prefs.hidden.efforts.sorted().map(JSONValue.string)),
                        "revision": prefs.revision.map { .int(Int($0)) } ?? .null,
                    ]
                }
                return [
                    "pane_id": .string(paneID),
                    "hidden_models": .array(hiddenModels.sorted().map(JSONValue.string)),
                    "hidden_efforts": .array(hiddenEfforts.sorted().map(JSONValue.string)),
                ]

            case .agentTitleSync:
                try requireCapability((state?.agentControlProtocolVersion ?? 0) >= 2, "Control-plane Agent title sync", hostName: hostName)
                guard
                    let windowID = p["window_id"]?.stringValue, !windowID.isEmpty,
                    let title = p["title"]?.stringValue, !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                    let conversationID = p["conversation_id"]?.stringValue, !conversationID.isEmpty,
                    let runtimeID = p["runtime_id"]?.stringValue, !runtimeID.isEmpty else {
                    throw APIError.invalidParams("window_id, title, conversation_id, and runtime_id are required.")
                }
                let windowPanes = transport.panes().filter { matchesWindow($0, windowID: windowID) }
                let resolvedPane: PaneState? = if let explicitPaneID = p["pane_id"]?.stringValue, !explicitPaneID.isEmpty {
                    transport.paneState(explicitPaneID)
                } else {
                    windowPanes.first { $0.agentControlTarget?.conversationID == conversationID || $0.effectiveControlConversationID == conversationID }
                        ?? windowPanes.first(where: \.isActive)
                        ?? windowPanes.first
                }
                guard let pane = resolvedPane, let workspace = pane.workspaceIdentity else {
                    throw APIError.notFound("Remote window '\(windowID)' has no cached workspace pane identity.")
                }
                guard let pluginID = p["plugin_id"]?.stringValue ?? pane.agentControlTarget?.pluginID ?? pane.agentSession?.pluginID else {
                    throw APIError.notFound("No active Agent session found in remote window '\(windowID)'.")
                }
                let target = AgentSessionControlTarget(
                    workspacePane: workspace,
                    pluginID: pluginID,
                    runtimeID: runtimeID,
                    conversationID: conversationID
                )
                let resp = try await send(SyncAgentSessionTitle(windowId: windowID, expectedTitle: title, target: target), paneId: pane.paneId, timeout: 30)
                if let feedback = resp.agentSessionRenameFeedback {
                    return AgentControlCLIService.encodeRenameFeedback(feedback)
                }
                return ["ok": .bool(true)]

            case .agentYoloGet:
                guard
                    let paneID = p["pane_id"]?.stringValue,
                    let pane = transport.paneState(paneID) else {
                    throw APIError.notFound("Remote pane not found.")
                }
                return ["pane_id": .string(paneID), "yolo_mode": .bool(pane.yoloMode)]

            case .agentYoloSet:
                guard let paneID = p["pane_id"]?.stringValue, let enabled = p["enabled"]?.boolValue else {
                    throw APIError.invalidParams("--pane and enabled are required.")
                }
                if enabled {
                    try await authorizer.authorize(
                        .operatorHumanConfirmed(
                            title: "Enable Remote Auto-Approve (YOLO)?",
                            message: "Allow CtrlX CLI to enable YOLO auto-approve on remote Host '\(hostName)' (\(pairID)), pane \(paneID)?"
                        ),
                        peer: peer
                    )
                }
                _ = try await send(SetYoloMode(enabled: enabled), paneId: paneID)
                return ["pane_id": .string(paneID), "yolo_mode": .bool(enabled)]

            case .agentHooksTrust:
                try requireCapability(state?.supportsAgentHookTrust == true, "Agent hook trust", hostName: hostName)
                guard
                    let paneID = p["pane_id"]?.stringValue,
                    let pane = transport.paneState(paneID),
                    let identity = pane.workspaceIdentity,
                    let pluginID = pane.agentSession?.pluginID else {
                    throw APIError.notFound("Remote pane has no active Agent session.")
                }
                try await authorizer.authorize(
                    .operatorHumanConfirmed(
                        title: "Trust Remote Agent Hooks?",
                        message: "Trust hooks for \(pluginID) on remote Host '\(hostName)' (\(pairID)), pane \(paneID)?"
                    ),
                    peer: peer
                )
                let resp = try await send(TrustAgentHooks(workspacePane: identity, refreshIfTrusted: true), paneId: paneID)
                return ["pane_id": .string(paneID), "trusted": .bool(resp.agentHookTrust != nil)]

            case .agentMarkHandled:
                let roomName = p["room"]?.stringValue ?? p["session_id"]?.stringValue
                if let roomName, !roomName.isEmpty {
                    let matchingPanes = transport.panes().filter { $0.sessionName == roomName }
                    guard !matchingPanes.isEmpty else {
                        throw APIError.notFound("Room '\(roomName)' not found on remote Host '\(hostName)'.")
                    }
                    var handled: [String] = []
                    for pane in matchingPanes {
                        _ = try await send(MarkHandled(), paneId: pane.paneId)
                        handled.append(pane.paneId)
                    }
                    return ["room": .string(roomName), "handled_panes": .array(handled.map(JSONValue.string)), "handled": .bool(true)]
                }
                guard let paneID = p["pane_id"]?.stringValue, !paneID.isEmpty else {
                    throw APIError.invalidParams("Specify --pane or --room for remote Host.")
                }
                guard transport.paneState(paneID) != nil || !transport.hasReceivedState() else {
                    throw APIError.notFound("Remote pane '\(paneID)' not found on Host '\(hostName)'.")
                }
                _ = try await send(MarkHandled(), paneId: paneID)
                return ["pane_id": .string(paneID), "handled_panes": .array([.string(paneID)]), "handled": .bool(true)]

            case .agentRestart:
                try requireCapability(state?.supportsAgentRestart == true, "Agent restart", hostName: hostName)
                guard
                    let paneID = p["pane_id"]?.stringValue,
                    let pane = transport.paneState(paneID),
                    let source = AgentForkSource(pane: pane),
                    let runtimeID = pane.agentSession?.processRuntimeID ?? pane.agentControlTarget?.runtimeID else {
                    throw APIError.notFound("Remote pane has no verified restartable Agent session.")
                }
                let logout = p["logout"]?.boolValue == true
                if logout {
                    try requireCapability(state?.supportsAgentLogout == true, "Agent logout", hostName: hostName)
                }
                let requestID = p["request_id"]?.stringValue.flatMap(UUID.init(uuidString:)) ?? UUID()
                let spec = RestartAgentSession(
                    requestID: requestID,
                    source: source,
                    runtimeID: runtimeID,
                    logoutBeforeResume: logout
                )
                _ = try await send(spec, paneId: paneID, timeout: 60)
                return ["pane_id": .string(paneID), "request_id": .string(requestID.uuidString), "restarted": .bool(true)]

            case .agentRecover:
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
                guard
                    let paneID = p["pane_id"]?.stringValue,
                    let pane = transport.paneState(paneID),
                    let recovery = pane.workspaceRecovery else {
                    throw APIError.notFound("Remote pane has no pending workspace recovery.")
                }
                guard recovery.allows(action) else {
                    throw APIError.invalidParams("Recovery action '\(actionRaw)' is not currently allowed for remote pane '\(paneID)'.")
                }
                _ = try await send(RecoverWorkspacePane(paneID: paneID, recovery: recovery, action: action), paneId: paneID, timeout: 60)
                return ["pane_id": .string(paneID), "action": .string(action.rawValue), "recovered": .bool(true)]

            case .agentHandoffRetry:
                try requireCapability(state?.supportsAgentHandoff == true, "Agent handoff", hostName: hostName)
                guard
                    let paneID = p["pane_id"]?.stringValue,
                    let pane = transport.paneState(paneID) else {
                    throw APIError.notFound("Remote pane not found.")
                }
                let handoffID: UUID
                if let explicit = p["handoff_id"]?.stringValue {
                    guard let parsed = UUID(uuidString: explicit) else {
                        throw APIError.invalidParams("handoff_id must be a valid UUID.")
                    }
                    handoffID = parsed
                } else if let existing = pane.handoff?.handoffID {
                    handoffID = existing
                } else {
                    throw APIError.notFound("Remote pane '\(paneID)' has no retryable Agent handoff.")
                }
                let requestID = p["request_id"]?.stringValue.flatMap(UUID.init(uuidString:)) ?? UUID()
                let resp = try await send(RetryAgentHandoffDelivery(requestID: requestID, handoffID: handoffID, paneID: paneID), paneId: paneID, timeout: 30)
                return [
                    "pane_id": .string(resp.paneId ?? paneID),
                    "handoff_id": .string(handoffID.uuidString),
                    "request_id": .string(requestID.uuidString),
                ]

            case .agentFormList:
                let paneFilter = p["pane_id"]?.stringValue
                let panes = transport.panes().filter { paneFilter == nil || $0.paneId == paneFilter }
                var forms: [JSONValue] = []
                for pane in panes {
                    guard let session = pane.agentSession, let open = session.state.openForm else { continue }
                    forms.append(.object([
                        "pane_id": .string(pane.paneId),
                        "plugin_id": .string(session.pluginID),
                        "request_id": .string(open.requestID),
                        "kind": .string(HostDiagnosticsCLI.openFormKind(open.request)),
                    ]))
                }
                return ["forms": .array(forms)]

            case .agentFormRespond:
                guard
                    let paneID = p["pane_id"]?.stringValue,
                    let requestID = p["request_id"]?.stringValue,
                    let pane = transport.paneState(paneID),
                    let session = pane.agentSession,
                    let open = session.state.openForm else {
                    throw APIError.notFound("No open form found on remote pane.")
                }
                guard open.requestID == requestID else {
                    throw APIError.invalidParams("Stale request_id '\(requestID)'; current remote request_id is '\(open.requestID)'.")
                }
                let response = try AgentControlCLIService.parseAgentResponse(params: p, openRequest: open.request)
                try await authorizer.authorize(
                    .operatorHumanConfirmed(
                        title: "Submit Remote Agent Form Response?",
                        message: "Deliver response for \(HostDiagnosticsCLI.openFormKind(open.request)) (\(requestID)) on remote Host '\(hostName)' (\(pairID)), pane \(paneID)?"
                    ),
                    peer: peer
                )
                let delivered = await transport.submitAgentResponse(session.paneId, session.pluginID, requestID, response)
                guard delivered else {
                    throw BridgeError(code: "remote_host_error", message: "Could not deliver remote form response.")
                }
                return ["pane_id": .string(paneID), "request_id": .string(requestID), "delivered": .bool(true)]

            case .notesRooms:
                try requireCapability(state?.roomNotesRevision != nil, "Room notes", hostName: hostName)
                let rooms = remoteRooms(transport: transport)
                return ["rooms": .array(rooms.map { .object(["id": .string($0.id.uuidString), "name": .string($0.name)]) })]

            case .notesList,
                 .notesGet,
                 .notesCreate,
                 .notesUpdate,
                 .notesPatch,
                 .notesThumbnail,
                 .notesSetStatus,
                 .notesSetReminderDate,
                 .notesDelete:
                return try await handleRemoteNotes(method, params: p, transport: transport)

            case .filesTabs:
                try requireCapability(state?.supportsFileBrowsing == true, "File browsing", hostName: hostName)
                let room = p["room"]?.stringValue
                let tabs = (state?.fileTabs ?? []).filter { tab in
                    guard let room, !room.isEmpty else { return true }
                    return tab.sessionName == room || tab.resourceSessionID == UUID(uuidString: room)
                }
                return try ["tabs": JSONValue(encoding: tabs)]

            case .filesOpen:
                try requireCapability(state?.supportsFileBrowsing == true, "File browsing", hostName: hostName)
                if let roomRaw = p["room"]?.stringValue, let roomID = UUID(uuidString: roomRaw) {
                    let resp = try await send(ResourceTabRequest(sessionID: roomID, operation: .open(kind: .files, location: p["path"]?.stringValue)), timeout: 30)
                    return try resp.resourceTab.map(encodeJSONObject) ?? ["ok": .bool(true)]
                }
                guard let paneID = p["pane_id"]?.stringValue, let pane = transport.paneState(paneID) else {
                    throw APIError.invalidParams("Specify --pane or resource --room UUID for remote Host.")
                }
                let explicitPath = p["path"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
                if let explicitPath, !explicitPath.isEmpty {
                    try requireCapability(
                        state?.supportsFileTabInitialDirectory == true,
                        "Opening a pane File Tab at an explicit path",
                        hostName: hostName
                    )
                }
                let resp = try await send(
                    BrowseFiles(.tabs(.open(
                        sessionName: pane.sessionName,
                        new: p["new"]?.boolValue == true,
                        initialDirectory: explicitPath?.isEmpty == false ? explicitPath : nil
                    ))),
                    paneId: paneID,
                    timeout: 30
                )
                return try resp.fileBrowser.map(encodeJSONObject) ?? ["ok": .bool(true)]

            case .filesClose:
                try requireCapability(state?.supportsFileBrowsing == true, "File browsing", hostName: hostName)
                guard let id = p["id"]?.stringValue.flatMap(UUID.init(uuidString:)) else {
                    throw APIError.invalidParams("id must be a file tab UUID.")
                }
                let resp = try await send(BrowseFiles(.tabs(.close(id: id))), timeout: 30)
                return try resp.fileBrowser.map(encodeJSONObject) ?? ["closed": .bool(true)]

            case .filesList:
                try requireCapability(state?.supportsFileBrowsing == true, "File browsing", hostName: hostName)
                var requestedPath = p["path"]?.stringValue
                let roomFilter = p["room"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
                let paneID = p["pane_id"]?.stringValue ?? ""
                if let roomFilter, !roomFilter.isEmpty {
                    if !paneID.isEmpty {
                        throw APIError.invalidParams("Specify either --room or --pane, not both.")
                    }
                    if requestedPath == nil {
                        guard let resolvedDir = resolveRemoteRoomDirectory(roomFilter, transport: transport) else {
                            throw APIError.notFound("Remote room '\(roomFilter)' directory is unavailable on Host '\(hostName)'.")
                        }
                        requestedPath = resolvedDir
                    }
                }
                let op = FileBrowserOperation.list(path: requestedPath, offset: p["offset"]?.intValue ?? 0, includeHidden: p["include_hidden"]?.boolValue == true)
                let resp = try await send(BrowseFiles(op), paneId: paneID, timeout: 30)
                return try resp.fileBrowser.map(encodeJSONObject) ?? [:]

            case .filesInfo:
                try requireCapability(state?.supportsFileBrowsing == true, "File browsing", hostName: hostName)
                guard let path = p["path"]?.stringValue else { throw APIError.invalidParams("path is required.") }
                let resp = try await send(BrowseFiles(.info(path: path)), paneId: p["pane_id"]?.stringValue ?? "", timeout: 30)
                return try resp.fileBrowser.map(encodeJSONObject) ?? [:]

            case .filesRepoInfo:
                try requireCapability(state?.supportsFileBrowsing == true && state?.supportsRepositoryFileLinks == true, "Repository file info", hostName: hostName)
                guard let path = p["path"]?.stringValue, !path.isEmpty else {
                    throw APIError.invalidParams("path is required.")
                }
                let paneID = p["pane_id"]?.stringValue ?? ""
                if !paneID.isEmpty {
                    guard let pane = transport.paneState(paneID), let paneContext = RepositoryFileContext(pane: pane) else {
                        throw APIError.notFound("Remote pane '\(paneID)' has no active Agent workspace context on Host '\(hostName)'.")
                    }
                    let resp = try await send(BrowseFiles(.repositoryInfo(path: path, context: paneContext)), paneId: paneID, timeout: 30)
                    return try resp.fileBrowser.map(encodeJSONObject) ?? [:]
                }
                try requireCapability(state?.supportsRepositoryFileQuery == true, "Directory-scoped repository file lookup", hostName: hostName)
                guard let projectDir = p["project_directory"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines), !projectDir.isEmpty else {
                    throw APIError.invalidParams("Specify --project-dir (or --pane) for remote `files repo-info`.")
                }
                let resp = try await send(BrowseFiles(.repositoryFile(path: path, projectDirectory: projectDir)), paneId: "", timeout: 30)
                return try resp.fileBrowser.map(encodeJSONObject) ?? [:]

            case .filesSearch:
                try requireCapability(state?.supportsFileBrowsing == true, "File browsing", hostName: hostName)
                guard let path = p["path"]?.stringValue, let query = p["query"]?.stringValue else {
                    throw APIError.invalidParams("path and query are required.")
                }
                let mode = FileBrowserSearchMode(rawValue: p["mode"]?.stringValue ?? "name") ?? .name
                let resp = try await send(
                    BrowseFiles(.search(path: path, query: query, mode: mode, includeHidden: p["include_hidden"]?.boolValue == true)),
                    paneId: p["pane_id"]?.stringValue ?? "",
                    timeout: 60
                )
                return try resp.fileBrowser.map(encodeJSONObject) ?? [:]

            case .filesRead,
                 .filesDownload:
                try requireCapability(state?.supportsFileDownloads == true, "File reading/downloads", hostName: hostName)
                guard let path = p["path"]?.stringValue else { throw APIError.invalidParams("path is required.") }
                let paneID = p["pane_id"]?.stringValue ?? ""
                let infoResp = try await send(BrowseFiles(.info(path: path)), paneId: paneID, timeout: 30)
                guard case let .info(entry)? = infoResp.fileBrowser else {
                    throw BridgeError(code: "remote_host_error", message: "Remote file metadata unavailable.")
                }
                let offset = p["offset"]?.intValue ?? 0
                let rev = p["revision"]?.stringValue ?? entry.revision
                let op: FileBrowserOperation = method == .filesRead
                    ? .read(path: entry.path, offset: offset, revision: rev)
                    : .download(path: entry.path, offset: offset, revision: rev)
                let resp = try await send(BrowseFiles(op), paneId: paneID, timeout: 60)
                guard case let .chunk(chunk)? = resp.fileBrowser else {
                    throw BridgeError(code: "remote_host_error", message: "Remote file chunk unavailable.")
                }
                return [
                    "path": .string(chunk.path),
                    "revision": .string(chunk.revision),
                    "offset": .int(chunk.offset),
                    "size": .int(entry.size),
                    "text": String(data: chunk.data, encoding: .utf8).map(JSONValue.string) ?? .null,
                    "data_base64": .string(chunk.data.base64EncodedString()),
                ]

            case .filesSaveMarkdown:
                try requireCapability(state?.supportsMarkdownEditing == true, "Markdown editing", hostName: hostName)
                guard let path = p["path"]?.stringValue, let rev = p["revision"]?.stringValue else {
                    throw APIError.invalidParams("path and revision are required.")
                }
                let data: Data
                if let file = p["local_file"]?.stringValue {
                    @Dependency(CLIFileReader.self) var reader
                    data = try await reader.read(file, FileBrowserLimits.maximumTextBytes)
                } else if let text = p["text"]?.stringValue {
                    data = Data(text.utf8)
                } else {
                    throw APIError.invalidParams("Either text or local_file is required.")
                }
                let resp = try await send(
                    BrowseFiles(.saveMarkdown(path: path, revision: rev, data: data)),
                    paneId: p["pane_id"]?.stringValue ?? "",
                    timeout: 30
                )
                return try resp.fileBrowser.map(encodeJSONObject) ?? ["saved": .bool(true)]

            case .filesUpload:
                try requireCapability(state?.supportsFileUploads == true, "File uploads", hostName: hostName)
                let paneID = p["pane_id"]?.stringValue ?? ""
                let finish = try await FilesCLIService.streamUpload(
                    params: p,
                    inspectDestination: { targetPath in
                        try await FilesCLIService.lookupDestination {
                            let resp = try await send(BrowseFiles(.info(path: targetPath)), paneId: paneID, timeout: 30)
                            guard let fb = resp.fileBrowser else {
                                throw BridgeError(code: "remote_host_error", message: "Remote Host did not return file metadata.")
                            }
                            return fb
                        }
                    },
                    sendUpload: { operation in
                        let timeout: TimeInterval = if case .begin = operation {
                            30
                        } else {
                            60
                        }
                        let resp = try await send(BrowseFiles(.upload(operation)), paneId: paneID, timeout: timeout)
                        return resp.fileBrowser ?? .uploaded(offset: 0, path: "")
                    }
                )
                return try encodeJSONObject(finish)

            case .resourcesList:
                let room = p["room"]?.stringValue
                return [
                    "resource_tabs": HostDiagnosticsCLI.resourceTabs(
                        files: state?.fileTabs ?? [],
                        browsers: state?.browserTabs ?? [],
                        simulators: state?.simulatorTabs ?? [],
                        room: room
                    ),
                ]

            case .resourcesAgents:
                try requireCapability(state?.independentResources != nil || state?.supportsResourceAuthorization == true, "Resource tabs", hostName: hostName)
                let roomID = try requireUUID(p, "room_id")
                let resp = try await send(ResourceTabRequest(sessionID: roomID, operation: .agents), timeout: 30)
                return try resp.resourceTab.map(encodeJSONObject) ?? ["agents": .array([])]

            case .resourcesOpen:
                try requireCapability(state?.independentResources != nil || state?.supportsResourceAuthorization == true, "Resource tabs", hostName: hostName)
                let roomID = try requireUUID(p, "room_id")
                guard let kindRaw = p["kind"]?.stringValue, let kind = ResourceTabKind(rawValue: kindRaw) else {
                    throw APIError.invalidParams("kind must be files, browser, or simulator.")
                }
                let resp = try await send(ResourceTabRequest(sessionID: roomID, operation: .open(kind: kind, location: p["location"]?.stringValue)), timeout: 30)
                return try resp.resourceTab.map(encodeJSONObject) ?? ["ok": .bool(true)]

            case .resourcesSendPath:
                try requireCapability(state?.independentResources != nil || state?.supportsResourceAuthorization == true, "Resource tabs", hostName: hostName)
                let roomID = try requireUUID(p, "room_id")
                let tabID = try requireUUID(p, "tab_id")
                guard
                    let path = p["path"]?.stringValue, !path.isEmpty,
                    let agentID = p["agent_id"]?.stringValue, !agentID.isEmpty else {
                    throw APIError.invalidParams("path and agent_id are required.")
                }
                let resp = try await send(ResourceTabRequest(sessionID: roomID, operation: .sendPath(tabID: tabID, path: path, agentID: agentID)), timeout: 30)
                return try resp.resourceTab.map(encodeJSONObject) ?? ["ok": .bool(true)]

            case .resourcesAuthorize:
                try requireCapability(state?.supportsResourceAuthorization == true, "Resource authorization", hostName: hostName)
                let roomID = try requireUUID(p, "room_id")
                let tabID = try requireUUID(p, "tab_id")
                guard
                    let kindRaw = p["kind"]?.stringValue, let kind = ResourceTabKind(rawValue: kindRaw),
                    let agentID = p["agent_id"]?.stringValue, !agentID.isEmpty else {
                    throw APIError.invalidParams("kind (files|browser|simulator) and agent_id are required.")
                }
                try await authorizer.authorize(
                    .operatorHumanConfirmed(
                        title: "Authorize Remote Resource Access?",
                        message: "Allow Agent '\(agentID)' to control \(kind.rawValue) tab \(tabID.uuidString) in room \(roomID.uuidString) on remote Host '\(hostName)' (\(pairID))?"
                    ),
                    peer: peer
                )
                let resp = try await send(ResourceTabRequest(sessionID: roomID, operation: .authorize(kind: kind, tabID: tabID, agentID: agentID)), timeout: 30)
                return try resp.resourceTab.map(encodeJSONObject) ?? ["authorized": .bool(true)]

            case .resourcesRevoke:
                try requireCapability(state?.independentResources != nil || state?.supportsResourceAuthorization == true, "Resource tabs", hostName: hostName)
                let roomID = try requireUUID(p, "room_id")
                let tabID = try requireUUID(p, "tab_id")
                guard let kindRaw = p["kind"]?.stringValue, let kind = ResourceTabKind(rawValue: kindRaw) else {
                    throw APIError.invalidParams("kind must be files, browser, or simulator.")
                }
                let resp = try await send(ResourceTabRequest(sessionID: roomID, operation: .revoke(kind: kind, tabID: tabID)), timeout: 30)
                return try resp.resourceTab.map(encodeJSONObject) ?? ["revoked": .bool(true)]

            case .resourcesReturnControl:
                try requireCapability(state?.independentResources != nil || state?.supportsResourceAuthorization == true, "Resource tabs", hostName: hostName)
                let roomID = try requireUUID(p, "room_id")
                let tabID = try requireUUID(p, "tab_id")
                guard let kindRaw = p["kind"]?.stringValue, let kind = ResourceTabKind(rawValue: kindRaw) else {
                    throw APIError.invalidParams("kind must be files, browser, or simulator.")
                }
                let resp = try await send(ResourceTabRequest(sessionID: roomID, operation: .returnControl(kind: kind, tabID: tabID)), timeout: 30)
                return try resp.resourceTab.map(encodeJSONObject) ?? ["ok": .bool(true)]

            case .resourcesCloseRoom:
                try requireCapability(state?.independentResources != nil || state?.supportsResourceAuthorization == true, "Resource tabs", hostName: hostName)
                let roomID = try requireUUID(p, "room_id")
                let resp = try await send(ResourceTabRequest(sessionID: roomID, operation: .closeSession), timeout: 30)
                return try resp.resourceTab.map(encodeJSONObject) ?? ["closed": .bool(true)]

            case .workflowLaunchCatalog,
                 .workflowList,
                 .workflowShow,
                 .workflowRuns,
                 .workflowRun,
                 .workflowInvocations,
                 .workflowText,
                 .workflowApprovals,
                 .workflowBackgroundResult,
                 .workflowValidate,
                 .workflowSave,
                 .workflowDelete,
                 .workflowStart,
                 .workflowPause,
                 .workflowResume,
                 .workflowRenew,
                 .workflowRemind,
                 .workflowEnd,
                 .workflowDeleteRun,
                 .workflowAcceptBackground,
                 .workflowDecideApproval,
                 .workflowAttachmentUpload,
                 .workflowAttachmentDiscard,
                 .scheduleList,
                 .scheduleShow,
                 .scheduleHistory,
                 .scheduleCreate,
                 .scheduleUpdate,
                 .scheduleEnable,
                 .scheduleDisable,
                 .scheduleDelete,
                 .scheduleRunNow,
                 .orbiterList,
                 .orbiterDirectory,
                 .orbiterShow,
                 .orbiterSettings,
                 .orbiterHistory,
                 .orbiterDraft,
                 .orbiterPrepare,
                 .orbiterSave,
                 .orbiterSetState,
                 .orbiterRunNow,
                 .orbiterClearBaseline,
                 .orbiterSend,
                 .orbiterRestore,
                 .orbiterOpen,
                 .orbiterDismissSuggestion,
                 .orbiterMainStatus,
                 .orbiterMainSetEnabled,
                 .orbiterMainCreate,
                 .orbiterMainReset,
                 .orbiterMainClearUnstarted:
                // Handled by `WorkflowOperatorCLIService` / `OrbiterCLIService` before `forward`.
                throw BridgeError(code: "remote_host_error", message: "Unexpected delegated method in forward: \(method.rawValue)")
            }
        }

        // MARK: - Remote Notes Helpers

        private static func handleRemoteNotes(
            _ method: RemoteMethod,
            params p: [String: JSONValue],
            transport: Transport
        ) async throws -> [String: JSONValue] {
            let state = transport.state
            let hostName = transport.hostName
            try requireCapability(state?.roomNotesRevision != nil, "Room notes", hostName: hostName)
            let roomID = try resolveRemoteNotesRoomID(p, transport: transport)

            func sendNotes(_ op: ManageRoomNotes.Operation) async throws -> RoomNotesReply {
                let cmd = ManageRoomNotes(roomID: roomID, operation: op)
                try RoomNotesWire.validate(cmd)
                let resp = try await transport.sendCommand(cmd.commandType, "", 30)
                guard let reply = resp.roomNotes else {
                    throw BridgeError(code: "remote_host_error", message: "Remote Host did not return notes reply.")
                }
                return reply
            }

            func fetchAllNotes() async throws -> (notes: [RoomNote], revision: UUID) {
                var reply = try await sendNotes(.list)
                var data = Data()
                var rev: UUID?
                var total: Int?
                while case let .chunk(chunk) = reply {
                    guard chunk.offset == data.count, chunk.total > 0, !chunk.data.isEmpty else {
                        throw RoomNotesWire.Failure("Remote Host returned an invalid notes page.")
                    }
                    rev = chunk.revision
                    total = chunk.total
                    data.append(chunk.data)
                    if data.count == chunk.total {
                        return try (RoomNotesWire.decode(data), chunk.revision)
                    }
                    reply = try await sendNotes(.read(offset: data.count, revision: chunk.revision))
                }
                if let rev, total == 0 {
                    return ([], rev)
                }
                throw RoomNotesWire.Failure("Remote Host did not return Room notes.")
            }

            func writeNotesOperation(_ op: ManageRoomNotes.Operation) async throws {
                switch op {
                case .saveContent,
                     .savePatch:
                    let cmd = ManageRoomNotes(roomID: roomID, operation: op)
                    if (try? RoomNotesWire.validate(cmd)) != nil {
                        _ = try await sendNotes(op)
                        return
                    }
                    let encoded = try JSONEncoder().encode(op)
                    guard encoded.count <= RoomNotesWire.maximumContentWriteBytes else {
                        throw RoomNotesWire.Failure("This note is too large to save on a remote Host.")
                    }
                    let transferID = UUID()
                    var offset = 0
                    while offset < encoded.count {
                        let end = min(encoded.count, offset + RoomNotesWire.chunkBytes)
                        _ = try await sendNotes(.writeChunk(transferID: transferID, offset: offset, total: encoded.count, data: encoded.subdata(in: offset..<end)))
                        offset = end
                    }
                default:
                    _ = try await sendNotes(op)
                }
            }

            let now = Date()
            let loaded = try await fetchAllNotes()

            switch method {
            case .notesList:
                let limit = p["limit"]?.intValue ?? 50
                let offset = p["offset"]?.intValue ?? 0
                guard (1...100).contains(limit), offset >= 0 else {
                    throw RoomNotesWire.Failure("Use limit 1...100 and a nonnegative offset.")
                }
                let status = p["status"]?.stringValue
                guard status == nil || RoomNoteStatus(rawValue: status ?? "") != nil else {
                    throw RoomNotesWire.Failure("Unknown note status.")
                }
                let filtered = loaded.notes.filter {
                    (status == nil || $0.status.rawValue == status) && (p["due"]?.boolValue != true || $0.isReminderDue(at: now))
                }
                let page = filtered.dropFirst(min(offset, filtered.count)).prefix(limit)
                return [
                    "room_id": .string(roomID.uuidString),
                    "revision": .string(loaded.revision.uuidString),
                    "notes": .array(page.map { .object(RoomNotesCLIService.summary($0, now: now)) }),
                    "total": .int(filtered.count),
                    "next_offset": offset + page.count < filtered.count ? .int(offset + page.count) : .null,
                ]

            case .notesGet:
                let id = try requireUUID(p, "id")
                guard let note = loaded.notes.first(where: { $0.id == id }) else {
                    throw APIError.notFound("This note does not exist in the selected remote Room.")
                }
                var value = RoomNotesCLIService.summary(note, now: now)
                value["text"] = .string(note.text)
                value["content"] = try JSONValue(encoding: note.content)
                return ["room_id": .string(roomID.uuidString), "revision": .string(loaded.revision.uuidString), "note": .object(value)]

            case .notesThumbnail:
                let id = try requireUUID(p, "id")
                guard let note = loaded.notes.first(where: { $0.id == id }) else {
                    throw APIError.notFound("This note does not exist in the selected remote Room.")
                }
                let targetImage = try RoomNotesCLIService.selectNoteImage(from: note, params: p)
                let preview = await targetImage.makePreview() ?? targetImage
                return [
                    "room_id": .string(roomID.uuidString),
                    "id": .string(id.uuidString),
                    "image_id": .string(targetImage.contentID),
                    "format": .string(preview.format.rawValue),
                    "data_base64": .string(preview.data.base64EncodedString()),
                ]

            case .notesCreate,
                 .notesUpdate:
                let id = try requireUUID(p, "id")
                let existing = loaded.notes.first(where: { $0.id == id })
                if method == .notesUpdate {
                    let expected = try requireUUID(p, "revision")
                    guard expected == loaded.revision else {
                        throw RoomNotesWire.Failure("Notes changed. Refresh the list or note and retry with its revision.")
                    }
                    guard existing != nil else {
                        throw RoomNotesWire.Failure("This note was deleted. Refresh Notes before editing.")
                    }
                    if existing?.richContent != nil, p["content_file"] == nil {
                        throw RoomNotesWire.Failure("This note contains images. Export it and use --content-file to preserve its ordered content.")
                    }
                }
                @Dependency(CLIFileReader.self) var fileReader
                let content = try await RoomNotesCLIService.loadContent(p, readFile: { path, limit in
                    try await fileReader.read(path, limit)
                })
                if !content.images.isEmpty {
                    try requireCapability(state?.supportsRoomNoteImages == true, "Room note images", hostName: hostName)
                }
                let op: ManageRoomNotes.Operation = state?.supportsRoomNoteImages == true
                    ? .saveContent(id: id, content: content, expectedContent: method == .notesCreate ? nil : existing?.content)
                    : .save(id: id, text: content.plainText, expectedText: method == .notesCreate ? nil : existing?.text)
                try await writeNotesOperation(op)
                let updated = try await fetchAllNotes()
                return ["room_id": .string(roomID.uuidString), "id": .string(id.uuidString), "revision": .string(updated.revision.uuidString)]

            case .notesPatch:
                let id = try requireUUID(p, "id")
                let expected = try requireUUID(p, "revision")
                guard expected == loaded.revision else {
                    throw RoomNotesWire.Failure("Notes changed. Refresh the list or note and retry with its revision.")
                }
                guard let existing = loaded.notes.first(where: { $0.id == id }) else {
                    throw RoomNotesWire.Failure("This note was deleted. Refresh Notes before editing.")
                }
                @Dependency(CLIFileReader.self) var fileReader
                let patch: RoomNoteContentPatch
                if let patchFile = p["patch_file"]?.stringValue {
                    let data = try await fileReader.read(patchFile, 16 * 1_024 * 1_024)
                    patch = try JSONDecoder().decode(RoomNoteContentPatch.self, from: data)
                } else if let rawPatch = p["patch"] {
                    patch = try rawPatch.decode(RoomNoteContentPatch.self)
                } else {
                    throw RoomNotesWire.Failure("Expected patch_file or patch JSON object.")
                }
                try await writeNotesOperation(.savePatch(id: id, patch: patch, expectedContentID: existing.content.contentID))
                let updated = try await fetchAllNotes()
                return ["room_id": .string(roomID.uuidString), "id": .string(id.uuidString), "revision": .string(updated.revision.uuidString)]

            case .notesSetStatus:
                try requireCapability(state?.supportsRoomNoteStatus == true, "Room note status", hostName: hostName)
                let id = try requireUUID(p, "id")
                let expected = try requireUUID(p, "revision")
                guard expected == loaded.revision else {
                    throw RoomNotesWire.Failure("Notes changed. Refresh the list or note and retry with its revision.")
                }
                guard let name = p["status"]?.stringValue, let status = RoomNoteStatus(rawValue: name) else {
                    throw RoomNotesWire.Failure("Choose active, pendingAcceptance or done.")
                }
                try await writeNotesOperation(.setStatus(id: id, status: status))
                let updated = try await fetchAllNotes()
                return ["room_id": .string(roomID.uuidString), "id": .string(id.uuidString), "revision": .string(updated.revision.uuidString)]

            case .notesSetReminderDate:
                try requireCapability(state?.supportsRoomNoteDates == true, "Room note reminder dates", hostName: hostName)
                let id = try requireUUID(p, "id")
                let expected = try requireUUID(p, "revision")
                guard expected == loaded.revision else {
                    throw RoomNotesWire.Failure("Notes changed. Refresh the list or note and retry with its revision.")
                }
                guard let existing = loaded.notes.first(where: { $0.id == id }) else {
                    throw RoomNotesWire.Failure("This note was deleted. Refresh Notes before editing.")
                }
                let date: RoomNoteDate?
                if p["date"] == .null {
                    date = nil
                } else {
                    guard let raw = p["date"]?.stringValue, let parsed = RoomNotesCLIService.parseDate(raw) else {
                        throw RoomNotesWire.Failure("Expected a valid YYYY-MM-DD date, or null to clear it.")
                    }
                    date = parsed
                }
                try await writeNotesOperation(.setReminderDate(id: id, date: date, expectedDate: existing.reminderDate))
                let updated = try await fetchAllNotes()
                return ["room_id": .string(roomID.uuidString), "id": .string(id.uuidString), "revision": .string(updated.revision.uuidString)]

            case .notesDelete:
                let id = try requireUUID(p, "id")
                let expected = try requireUUID(p, "revision")
                guard expected == loaded.revision else {
                    throw RoomNotesWire.Failure("Notes changed. Refresh the list or note and retry with its revision.")
                }
                try await writeNotesOperation(.delete(id: id))
                let updated = try await fetchAllNotes()
                return ["room_id": .string(roomID.uuidString), "id": .string(id.uuidString), "revision": .string(updated.revision.uuidString)]

            default:
                throw APIError.invalidParams("Unsupported remote notes method: \(method.rawValue)")
            }
        }

        // MARK: - Helpers

        private static func remoteRooms(transport: Transport) -> [ResourceRoom] {
            var byID: [UUID: ResourceRoom] = [:]
            for room in transport.state?.independentResources?.rooms ?? [] {
                byID[room.id] = room
            }
            for pane in transport.panes() {
                guard let id = pane.workspaceIdentity?.sessionID, byID[id] == nil else { continue }
                byID[id] = ResourceRoom(id: id, name: pane.sessionName, directory: pane.currentPath ?? "")
            }
            return byID.values.sorted { $0.name < $1.name }
        }

        private static func resolveRemoteRoomUUID(_ nameOrID: String, transport: Transport) throws -> UUID {
            if let uuid = UUID(uuidString: nameOrID) {
                return uuid
            }
            let matches = remoteRooms(transport: transport).filter { $0.name == nameOrID }
            guard matches.count == 1, let match = matches.first else {
                throw APIError.notFound("Remote room '\(nameOrID)' not found or ambiguous.")
            }
            return match.id
        }

        private static func resolveRemoteNotesRoomID(_ p: [String: JSONValue], transport: Transport) throws -> UUID {
            let room = p["room"]?.stringValue
            let pane = p["pane_id"]?.stringValue
            guard room == nil || pane == nil else {
                throw RoomNotesWire.Failure("Choose one Room or pane target.")
            }
            if let room, !room.isEmpty {
                return try resolveRemoteRoomUUID(room, transport: transport)
            }
            if let pane, !pane.isEmpty, let id = transport.paneState(pane)?.workspaceIdentity?.sessionID {
                return id
            }
            throw RoomNotesWire.Failure("Use --room (name or UUID) for remote notes. List targets with `ctrlx notes rooms --host \(transport.pairID)`.")
        }

        private static func resolveRemoteRoomDirectory(_ roomNameOrID: String, transport: Transport) -> String? {
            if let uuid = UUID(uuidString: roomNameOrID) {
                if let res = transport.state?.independentResources?.rooms.first(where: { $0.id == uuid }), !res.directory.isEmpty {
                    return res.directory
                }
                if let pane = transport.panes().first(where: { $0.workspaceIdentity?.sessionID == uuid }), let cwd = pane.currentPath, !cwd.isEmpty {
                    return cwd
                }
            }
            if let pane = transport.panes().first(where: { $0.sessionName == roomNameOrID }), let cwd = pane.currentPath, !cwd.isEmpty {
                return cwd
            }
            if let res = transport.state?.independentResources?.rooms.first(where: { $0.name == roomNameOrID }), !res.directory.isEmpty {
                return res.directory
            }
            return nil
        }

        private static func requireCapability(_ supported: Bool, _ name: String, hostName: String) throws {
            guard supported else {
                throw BridgeError(
                    code: "unsupported_on_remote_host",
                    message: "\(name) is not advertised by remote Host '\(hostName)'. Update CtrlX on that Mac."
                )
            }
        }

        private static func requireUUID(_ p: [String: JSONValue], _ key: String) throws -> UUID {
            guard let raw = p[key]?.stringValue, let id = UUID(uuidString: raw) else {
                throw APIError.invalidParams("\(key) must be a valid UUID.")
            }
            return id
        }

        private static func arrayOfStrings(_ value: JSONValue?) -> [String]? {
            guard case let .array(items) = value else { return nil }
            return items.compactMap(\.stringValue)
        }

        package nonisolated static func unwrapCommandResult(
            _ result: Result<CommandResponseMessage, any Error>
        ) throws -> CommandResponseMessage {
            switch result {
            case let .success(response):
                guard response.success else {
                    let raw = response.error ?? "Remote Host rejected the command."
                    throw Self.remoteRejectionError(raw)
                }
                return response
            case let .failure(error):
                // ViewerRelayClient converts remote `CommandResponseMessage(success: false)`
                // into `ViewerRelayClientError.commandFailed(message)`. Preserve that
                // distinction so callers can tell Host rejections apart from link errors (R46).
                if
                    let relayError = error as? ViewerRelayClientError,
                    case let .commandFailed(message) = relayError {
                    throw Self.remoteRejectionError(message)
                }
                throw BridgeError(code: "remote_transport_error", message: error.localizedDescription)
            }
        }

        nonisolated private static func remoteRejectionError(_ message: String) -> BridgeError {
            if message.hasPrefix("[vault_"), let close = message.firstIndex(of: "]") {
                let code = String(message[message.index(after: message.startIndex)..<close])
                let detail = String(message[message.index(after: close)...]).trimmingCharacters(in: .whitespaces)
                return BridgeError(code: code, message: detail.isEmpty ? message : detail)
            }
            return BridgeError(code: "remote_command_failed", message: message)
        }

        private static func sendRawCommand(
            _ commandType: CommandType,
            paneId: String,
            on connection: ViewerConnection,
            timeout: TimeInterval
        ) async throws -> CommandResponseMessage {
            let result = await connection.relayClient.sendCommand(
                AnyCommandSpec(commandType: commandType),
                paneId: paneId,
                timeout: timeout
            )
            return try unwrapCommandResult(result)
        }

        /// Maps all documented `send-key` names (matching local `InputCommands` / `TmuxService`)
        /// to explicit `TmuxKey` values and rejects unknown key names cleanly.
        package nonisolated static func mapTmuxKey(_ key: String) throws -> TmuxKey {
            let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
            let lowered = trimmed.lowercased()
            switch lowered {
            case "enter",
                 "return":
                return .enter
            case "s-enter",
                 "shift-enter":
                return .shiftEnter
            case "tab":
                return .tab
            case "btab",
                 "backtab",
                 "s-tab",
                 "shift-tab":
                return .backtab
            case "escape",
                 "esc":
                return .escape
            case "space":
                return .space
            case "backspace",
                 "bspace":
                return .backspace
            case "delete",
                 "dc":
                return .delete
            case "up":
                return .up
            case "down":
                return .down
            case "left":
                return .left
            case "right":
                return .right
            case "home":
                return .home
            case "end":
                return .end
            case "pageup",
                 "ppage":
                return .pageUp
            case "pagedown",
                 "npage":
                return .pageDown
            default:
                if lowered.hasPrefix("c-"), lowered.count == 3, let ch = lowered.last {
                    return .ctrl(ch)
                }
                if lowered.hasPrefix("ctrl+"), lowered.count == 6, let ch = lowered.last {
                    return .ctrl(ch)
                }
                if lowered.hasPrefix("m-"), lowered.count == 3, let ch = lowered.last {
                    return .alt(ch)
                }
                if lowered.hasPrefix("alt+"), lowered.count == 5, let ch = lowered.last {
                    return .alt(ch)
                }
                throw APIError.invalidParams("Unsupported key name '\(key)'. Supported: enter, tab, backtab, escape, space, backspace, delete, up, down, left, right, home, end, pageup, pagedown, C-<key>, M-<key>.")
            }
        }

        private static func resolveRemoteSessionName(from p: [String: JSONValue], transport: Transport) throws -> String {
            if let session = p["session_id"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines), !session.isEmpty {
                return session
            }
            if let paneID = p["pane_id"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines), !paneID.isEmpty {
                guard let pane = transport.paneState(paneID), !pane.sessionName.isEmpty else {
                    throw APIError.notFound("Remote pane '\(paneID)' not found on Host '\(transport.hostName)'.")
                }
                return pane.sessionName
            }
            throw APIError.invalidParams("Specify --room or --pane for remote Host.")
        }

        private static func matchesWindow(_ pane: PaneState, windowID: String) -> Bool {
            guard !pane.sessionName.isEmpty else { return false }
            return pane.stableWindowId == windowID || pane.windowId == windowID || pane.tmuxWindowId == windowID
        }

        private static func decodeHex(_ hex: String) -> Data? {
            let cleaned = hex.replacingOccurrences(of: " ", with: "")
            guard !cleaned.isEmpty, cleaned.count.isMultiple(of: 2) else { return nil }
            var data = Data()
            var idx = cleaned.startIndex
            while idx < cleaned.endIndex {
                let next = cleaned.index(idx, offsetBy: 2)
                guard let byte = UInt8(cleaned[idx..<next], radix: 16) else { return nil }
                data.append(byte)
                idx = next
            }
            return data
        }

        private static func encodeJSONObject(_ value: some Encodable) throws -> [String: JSONValue] {
            guard case let .object(dict) = try JSONValue(encoding: value) else {
                return try ["value": JSONValue(encoding: value)]
            }
            return dict
        }
    }

    /// Lightweight `CommandSpec` wrapper so `CLIRemoteHostBridge.Transport` can
    /// accept type-erased `CommandType` values without duplicating `sendCommand`.
    private struct AnyCommandSpec: CommandSpec {
        package typealias Response = CommandResponseMessage
        package let commandType: CommandType
    }
#endif
