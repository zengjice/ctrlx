#if os(macOS)
    import CtrlxServerCore
    import CtrlxServerWorkflows
    import CtrlxCore
    import CtrlxNetworking
    import CtrlxPluginProtocol
    import Dependencies
    import Foundation

    /// Host-side CLI handler for operational diagnostics (Dashboard, App Updates,
    /// Pairing, License, Feishu, Host Reconnect) and Phase 1 Room/Tab/Pane/Input
    /// orchestration commands.
    @MainActor
    package enum HostOpsCLIService {
        package nonisolated static let methods: [String] = [
            "host.dashboard",
            "host.reconnect",
            "app.update.check",
            "app.update.install",
            "pairing.status",
            "pairing.code",
            "pairing.unpair",
            "license.status",
            "feishu.status",
            "session.rename",
            "window.move_to_room",
            "window.reorder",
            "room.tab_layout",
            "room.workbench_layout",
            "pane.resize",
            "pane.processes",
            "input.paste",
            "input.send_raw",
            "input.drop_files",
        ]

        package static func handle(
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
            } catch {
                return .init(id: request.id, error: .init(code: "host_ops_failed", message: error.localizedDescription))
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
            case "host.dashboard":
                let snapshot = try await coordinator.dashboardSnapshot()
                return try encodeJSONObject(snapshot)

            case "host.reconnect":
                try await authorizer.authorize(.operatorStandard, peer: peer)
                guard let hostID = p["pair_id"]?.stringValue, !hostID.isEmpty else {
                    throw APIError.invalidParams("pair_id is required.")
                }
                guard let connection = coordinator.viewerConnectionManager?.connection(for: hostID) else {
                    throw APIError.notFound("Unknown paired Host '\(hostID)'. Refresh `ctrlx hosts list`.")
                }
                await connection.reconnectImmediately()
                return ["pair_id": .string(hostID), "reconnecting": .bool(true)]

            case "app.update.check":
                await coordinator.ctrlXAppUpdateService.refresh()
                return try encodeJSONObject(coordinator.ctrlXAppUpdateService.state)

            case "app.update.install":
                let version = p["version"]?.stringValue ?? coordinator.ctrlXAppUpdateService.state.latestVersion
                let build = p["build"]?.stringValue ?? coordinator.ctrlXAppUpdateService.state.latestBuild
                guard let version, !version.isEmpty, let build, !build.isEmpty else {
                    throw APIError.notFound("No available CtrlX update version/build found. Run `ctrlx app update check` first.")
                }
                try await authorizer.authorize(
                    .operatorHumanConfirmed(
                        title: "Install CtrlX App Update?",
                        message: "Allow CtrlX CLI to download and install CtrlX update \(version) (build \(build))?"
                    ),
                    peer: peer
                )
                try await coordinator.ctrlXAppUpdateService.install(version: version, build: build)
                return try encodeJSONObject(coordinator.ctrlXAppUpdateService.state)

            case "pairing.status":
                let manager = coordinator.pairingManager
                let stateText = switch manager?.state {
                case .none,
                     .idle: "idle"
                case .generatingCode: "generating_code"
                case .waitingForPairing: "waiting_for_pairing"
                case let .error(msg): "error: \(msg)"
                }
                let viewers: [JSONValue] = (manager?.pairedViewers ?? []).map { viewer in
                    let connected = coordinator.connectedViewerManager?.connection(for: viewer.id)?.isViewerConnected == true
                    return .object([
                        "id": .string(viewer.id),
                        "name": .string(viewer.displayName),
                        "connected": .bool(connected),
                    ])
                }
                let hosts: [JSONValue] = coordinator.settings.pairedHosts.map { host in
                    let conn = coordinator.viewerConnectionManager?.connection(for: host.id)
                    return .object([
                        "id": .string(host.id),
                        "name": .string(host.displayName),
                        "host_connected": .bool(conn?.isHostConnected == true),
                        "relay_connected": .bool(conn?.isRelayConnected == true),
                    ])
                }
                return [
                    "state": .string(stateText),
                    "paired_viewers": .array(viewers),
                    "paired_hosts": .array(hosts),
                ]

            case "pairing.code":
                try await authorizer.authorize(
                    .operatorHumanConfirmed(
                        title: "Generate Pairing Code?",
                        message: "Allow CtrlX CLI to generate a temporary device pairing code for this Mac?"
                    ),
                    peer: peer
                )
                guard let manager = coordinator.pairingManager else {
                    throw APIError.notFound("Pairing manager is unavailable.")
                }
                await manager.generatePairingCode()
                if case let .waitingForPairing(code, expiresAt) = manager.state {
                    return [
                        "code": .string(code),
                        "expires_at": .string(ISO8601DateFormatter().string(from: expiresAt)),
                    ]
                }
                if case let .error(msg) = manager.state {
                    throw APIError.notFound(msg)
                }
                throw APIError.notFound("Failed to generate pairing code.")

            case "pairing.unpair":
                let deviceID = p["device_id"]?.stringValue
                let all = p["all"]?.boolValue == true
                guard all || (deviceID?.isEmpty == false) else {
                    throw APIError.invalidParams("Provide device_id or all=true.")
                }
                let label = all ? "ALL paired viewers" : "device '\(deviceID ?? "")'"
                try await authorizer.authorize(
                    .operatorHumanConfirmed(
                        title: "Unpair Device?",
                        message: "Allow CtrlX CLI to unpair \(label) from this Mac?"
                    ),
                    peer: peer
                )
                guard let manager = coordinator.pairingManager else {
                    throw APIError.notFound("Pairing manager is unavailable.")
                }
                if all {
                    await manager.unpairAll()
                } else if let deviceID {
                    await manager.unpair(deviceId: deviceID)
                }
                return ["unpaired": .bool(true)]

            case "license.status":
                let mgr = coordinator.licenseManager
                let status = mgr.status
                return [
                    "state": status.map { .string($0.state.rawValue) } ?? .string("unknown"),
                    "trial_days_left": mgr.trialDaysLeft.map(JSONValue.int) ?? .null,
                    "expires_at": status?.expiresAt.map { .string(ISO8601DateFormatter().string(from: $0)) } ?? .null,
                    "has_status": .bool(status != nil),
                ]

            case "feishu.status":
                guard let feishu = coordinator.feishu else {
                    return ["enabled": .bool(false), "status": .string("Unavailable"), "issue": .null]
                }
                return [
                    "enabled": .bool(feishu.state.enabled),
                    "status": .string(feishu.status),
                    "issue": feishu.issue.map(JSONValue.string) ?? .null,
                    "configuring": .bool(feishu.isConfiguring),
                ]

            case "session.rename":
                try await authorizer.authorize(.operatorStandard, peer: peer)
                guard
                    let fromName = p["session_id"]?.stringValue, !fromName.isEmpty,
                    let newName = p["new_name"]?.stringValue, !newName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    throw APIError.invalidParams("session_id and new_name are required.")
                }
                let target = try await coordinator.tmuxService.captureWorkspacePane(target: TmuxService.sessionTarget(fromName))
                try await coordinator.tmuxService.renameSession(from: fromName, to: newName, expectedWorkspacePane: target.identity)
                let allPanes = await coordinator.tmuxService.refreshPanes()
                coordinator.agentBrowser.updateBrowserRoutes(allPanes)
                coordinator.hostFileTabs.updateRoutes(allPanes)
                coordinator.agentSimulator.updateSimulatorRoutes(allPanes)
                coordinator.windowManager.updatePaneStates(from: allPanes, observedAt: coordinator.tmuxService.lastRefreshStartedAt)
                await coordinator.paneStreamManager.updateMonitoring(panes: allPanes)
                await coordinator.connectedViewerManager?.pushSessionStateToAll()
                return ["renamed": .bool(true), "from": .string(fromName), "to": .string(newName)]

            case "window.move_to_room":
                try await authorizer.authorize(.operatorStandard, peer: peer)
                guard let windowID = p["window_id"]?.stringValue, !windowID.isEmpty else {
                    throw APIError.invalidParams("window_id is required.")
                }
                let captured = try await coordinator.tmuxService.captureWorkspacePane(target: windowID)
                @Dependency(HostIdentityClient.self) var hostIdentity
                let hostID = try await hostIdentity.load()
                let destination: MoveAgentTab.Destination
                if let newRoomName = p["new_room"]?.stringValue, !newRoomName.isEmpty {
                    destination = .newRoom(newRoomName)
                } else if let targetRoomRaw = p["to_room"]?.stringValue, !targetRoomRaw.isEmpty {
                    if let uuid = UUID(uuidString: targetRoomRaw) {
                        destination = .room(uuid)
                    } else if let matched = coordinator.resourceRooms.availableSessions.first(where: { $0.name == targetRoomRaw }) {
                        destination = .room(matched.id)
                    } else if
                        let paneMatch = coordinator.windowManager.paneStates.values.first(where: { $0.sessionName == targetRoomRaw }),
                        let sessionUUID = paneMatch.workspaceIdentity?.sessionID {
                        destination = .room(sessionUUID)
                    } else {
                        throw APIError.notFound("Destination room '\(targetRoomRaw)' not found.")
                    }
                } else {
                    throw APIError.invalidParams("Specify either to_room or new_room.")
                }
                let request = MoveAgentTab(
                    hostID: hostID,
                    paneID: captured.info.paneId,
                    source: captured.identity,
                    destination: destination
                )
                try await coordinator.moveAgentTab(request)
                return ["moved": .bool(true), "pane_id": .string(captured.info.paneId)]

            case "window.reorder":
                try await authorizer.authorize(.operatorStandard, peer: peer)
                guard
                    let sessionName = p["session_id"]?.stringValue, !sessionName.isEmpty,
                    case let .array(rawIDs) = p["window_ids"] else {
                    throw APIError.invalidParams("session_id and window_ids array are required.")
                }
                let ids = rawIDs.compactMap(\.stringValue)
                guard !ids.isEmpty else { throw APIError.invalidParams("window_ids must not be empty.") }
                let target = try await coordinator.tmuxService.captureWorkspacePane(target: TmuxService.sessionTarget(sessionName))
                try await coordinator.tmuxService.moveWindows(in: sessionName, to: ids, expectedWorkspacePane: target.identity)
                let allPanes = await coordinator.tmuxService.refreshPanes()
                coordinator.windowManager.updatePaneStates(from: allPanes, observedAt: coordinator.tmuxService.lastRefreshStartedAt)
                await coordinator.connectedViewerManager?.pushSessionStateToAll()
                return ["reordered": .bool(true), "window_ids": .array(ids.map(JSONValue.string))]

            case "room.tab_layout":
                try await authorizer.authorize(.operatorStandard, peer: peer)
                guard let requestValue = p["request"] else {
                    throw APIError.invalidParams("request EditRoomTabLayout JSON object is required.")
                }
                let editRequest = try requestValue.decode(EditRoomTabLayout.self)
                try await coordinator.editRoomTabLayout(editRequest)
                return ["updated": .bool(true)]

            case "room.workbench_layout":
                try await authorizer.authorize(.operatorStandard, peer: peer)
                guard let sessionName = p["session_id"]?.stringValue, !sessionName.isEmpty else {
                    throw APIError.invalidParams("session_id is required.")
                }
                let clear = p["clear"]?.boolValue == true
                if clear {
                    let existing = coordinator.windowManager.sharedTerminalLayouts[sessionName]
                    let left = existing?.leftWindowId ?? ""
                    let removed = existing?.rightWindowIds ?? []
                    let spec = SetSharedTerminalLayout(
                        sessionName: sessionName,
                        leftWindowId: left,
                        rightWindowIds: [],
                        selectedRightWindowId: nil,
                        splitRatio: 0.5,
                        removedRightWindowIds: removed.isEmpty ? nil : removed
                    )
                    let cmd = CommandMessage(paneId: "", command: .setSharedTerminalLayout(spec))
                    let resp = await AppCoordinator.handleSharedTerminalLayout(
                        command: cmd,
                        spec: spec,
                        tmuxService: coordinator.tmuxService,
                        windowManager: coordinator.windowManager,
                        connectionManager: coordinator.connectedViewerManager
                    )
                    guard resp.success else { throw APIError.invalidParams(resp.error ?? "Failed to clear workbench layout.") }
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
                    splitRatio: ratio
                )
                let cmd = CommandMessage(paneId: "", command: .setSharedTerminalLayout(spec))
                let resp = await AppCoordinator.handleSharedTerminalLayout(
                    command: cmd,
                    spec: spec,
                    tmuxService: coordinator.tmuxService,
                    windowManager: coordinator.windowManager,
                    connectionManager: coordinator.connectedViewerManager
                )
                guard resp.success else { throw APIError.invalidParams(resp.error ?? "Failed to set workbench layout.") }
                return ["updated": .bool(true)]

            case "pane.resize":
                try await authorizer.authorize(.operatorStandard, peer: peer)
                guard
                    let width = p["width"]?.intValue, width > 0,
                    let height = p["height"]?.intValue, height > 0 else {
                    throw APIError.invalidParams("Positive width and height are required.")
                }
                let target = try await AppCoordinator.resolvePaneTarget(p["pane_id"]?.stringValue, tmux: coordinator.tmuxService)
                try await coordinator.tmuxService.fitWindow(target.info.paneId, width: width, height: height, expectedWorkspacePane: target.identity)
                let allPanes = await coordinator.tmuxService.refreshPanes()
                coordinator.windowManager.updatePaneStates(from: allPanes, observedAt: coordinator.tmuxService.lastRefreshStartedAt)
                await coordinator.connectedViewerManager?.pushSessionStateToAll()
                return ["pane_id": .string(target.info.paneId), "width": .int(width), "height": .int(height)]

            case "pane.processes":
                let explicitWindow = p["window_id"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
                let explicitPane = p["pane_id"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
                if explicitWindow?.isEmpty == false, explicitPane?.isEmpty == false {
                    throw APIError.invalidParams("Specify either window_id or pane_id, not both.")
                }
                let targetWindowID: String
                if let explicitWindow, !explicitWindow.isEmpty {
                    let captured = try await coordinator.tmuxService.captureWorkspacePane(target: explicitWindow)
                    targetWindowID = captured.info.windowId
                } else {
                    let target = try await AppCoordinator.resolvePaneTarget(explicitPane, tmux: coordinator.tmuxService)
                    targetWindowID = target.info.windowId
                }
                let processes = await coordinator.tmuxService.runningProcesses(inWindow: targetWindowID)
                let encodedProcesses: [JSONValue] = processes.map { proc in
                    .object([
                        "pane_index": .int(proc.paneIndex),
                        "name": .string(proc.name),
                        "is_foreground": .bool(proc.isForeground),
                    ])
                }
                return ["window_id": .string(targetWindowID), "processes": .array(encodedProcesses)]

            case "input.paste":
                guard let text = p["text"]?.stringValue else {
                    throw APIError.invalidParams("text is required.")
                }
                guard text.utf8.count <= PasteTerminalText.maximumUTF8Bytes else {
                    throw APIError.invalidParams("Paste text exceeds 64 KiB.")
                }
                guard !text.contains(DroppedPathFormatter.bracketedPasteEnd) else {
                    throw APIError.invalidParams("Paste text contains a bracketed-paste-end control sequence.")
                }
                let target = try await AppCoordinator.resolvePaneTarget(p["pane_id"]?.stringValue, tmux: coordinator.tmuxService)
                if !text.isEmpty {
                    try await coordinator.tmuxService.loadAndPasteBuffer(
                        target: target.info.paneId,
                        content: text,
                        bufferName: "ctrlx-cli-paste-\(UUID().uuidString)",
                        preserveLineFeeds: true,
                        expectedWorkspacePane: target.identity
                    )
                }
                return ["ok": .bool(true), "pane_id": .string(target.info.paneId)]

            case "input.send_raw":
                guard let hex = p["hex"]?.stringValue, let bytes = Self.decodeHex(hex) else {
                    throw APIError.invalidParams("hex must be an even-length hexadecimal string.")
                }
                let target = try await AppCoordinator.resolvePaneTarget(p["pane_id"]?.stringValue, tmux: coordinator.tmuxService)
                let sent = try await coordinator.paneStreamManager.sendRawBytesIfConnected(
                    paneId: target.info.paneId,
                    data: bytes,
                    expectedWorkspacePane: target.identity
                )
                if !sent {
                    try await coordinator.tmuxService.sendRawBytes(target.info.paneId, data: bytes, expectedWorkspacePane: target.identity)
                }
                return ["ok": .bool(true), "pane_id": .string(target.info.paneId), "bytes": .int(bytes.count)]

            case "input.drop_files":
                try await authorizer.authorize(.operatorStandard, peer: peer)
                guard case let .array(rawPaths) = p["paths"] else {
                    throw APIError.invalidParams("paths array is required.")
                }
                let paths = rawPaths.compactMap(\.stringValue)
                guard !paths.isEmpty else { throw APIError.invalidParams("paths must not be empty.") }
                let target = try await AppCoordinator.resolvePaneTarget(p["pane_id"]?.stringValue, tmux: coordinator.tmuxService)
                let quoted = paths.map(\.posixSingleQuoted).joined(separator: " ")
                try await coordinator.tmuxService.loadAndPasteBuffer(
                    target: target.info.paneId,
                    content: quoted,
                    bufferName: "ctrlx-cli-drop-\(UUID().uuidString)",
                    preserveLineFeeds: false,
                    expectedWorkspacePane: target.identity
                )
                return ["ok": .bool(true), "pane_id": .string(target.info.paneId), "count": .int(paths.count)]

            default:
                throw APIError.invalidParams("Unsupported host ops method: \(request.method)")
            }
        }

        private static func decodeHex(_ hex: String) -> Data? {
            let cleaned = hex.replacingOccurrences(of: " ", with: "")
            guard !cleaned.isEmpty, cleaned.count.isMultiple(of: 2) else { return nil }
            var data = Data()
            data.reserveCapacity(cleaned.count / 2)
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
#endif
