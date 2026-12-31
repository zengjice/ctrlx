import CtrlxServerCore
import CtrlxServerWorkflows
import CtrlxCore
import CtrlxNetworking
import Dependencies
import Foundation

/// Projection deliberately excludes credentials, transcripts and launch commands.
package enum HostDiagnosticsCLI {
    package static func workspace(panes: [String: PaneState], rooms: [ResourceRoom], room: String?, deadPaneIDs: Set<UUID>? = nil, knownPaneIDs: Set<UUID>? = nil) -> [String: JSONValue] {
        let selected = panes.values.filter { room == nil || $0.sessionName == room || (UUID(uuidString: room ?? "") != nil && $0.workspaceIdentity?.sessionID == UUID(uuidString: room ?? "")) }
        let values: [JSONValue] = selected.sorted { $0.target < $1.target }.map { pane in
            let openForm: JSONValue = if let form = pane.agentSession?.state.openForm {
                .object([
                    "request_id": .string(form.requestID),
                    "kind": .string(Self.openFormKind(form.request)),
                    "status_label": .string(pane.agentSession?.statusLabel ?? "Awaiting input"),
                ])
            } else {
                .null
            }
            var value: [String: JSONValue] = [
                "pane_id": .string(pane.paneId), "room": .string(pane.sessionName),
                "window_id": .string(pane.stableWindowId), "window_name": .string(pane.windowName),
                "directory": pane.currentPath.map(JSONValue.string) ?? .null,
                "plugin_id": pane.agentSession.map { .string($0.pluginID) } ?? .null, "dead": .null,
                "conversation_id": pane.claudeSessionID.map(JSONValue.string) ?? .null,
                "control_target": pane.agentControlTarget.map(APIPaneInfo.encodeControlTarget) ?? .null,
                "agent_state": APIPaneInfo.cliStateName(for: pane.agentSession).map(JSONValue.string) ?? .null,
                "yolo_mode": .bool(pane.yoloMode),
                "permission_mode": pane.permissionMode.map(JSONValue.string) ?? .null,
                "open_form": openForm,
                "recovery": pane.workspaceRecovery.map { recovery in .object([
                    "reason": .string(recovery.reason), "blocks_input": .bool(recovery.blocksInput),
                    "can_resume": .bool(recovery.canResume), "can_retry": .bool(recovery.canRetry),
                ]) } ?? .null,
            ]
            if let identity = pane.workspaceIdentity {
                value["room_id"] = .string(identity.sessionID.uuidString)
                value["workspace_pane_id"] = .string(identity.paneID.uuidString)
                value["workspace_window_id"] = .string(identity.windowID.uuidString)
                value["dead"] = knownPaneIDs?.contains(identity.paneID) == false ? .null : deadPaneIDs.map { .bool($0.contains(identity.paneID)) } ?? .null
            }
            return .object(value)
        }
        return ["panes": .array(values), "rooms": .array(rooms.filter { room == nil || $0.name == room || $0.id == UUID(uuidString: room ?? "") }.map { .object(["id": .string($0.id.uuidString), "name": .string($0.name), "directory": .string($0.directory)]) })]
    }

    package static func openFormKind(_ request: AgentResponseRequest) -> String {
        switch request {
        case .prompt: "prompt"
        case .replyAfterStop: "reply_after_stop"
        case .permission: "permission"
        case .askUserQuestion: "question"
        case .approvePlan: "plan"
        }
    }

    package static func resourceTabs(files: [HostFileTab], browsers: [RemoteBrowserTab], simulators: [RemoteSimulatorTab], room: String?) -> JSONValue {
        func row(_ id: UUID, kind: String, name: String, roomID: UUID?, title: String, pane: String?) -> JSONValue? {
            guard room == nil || name == room || (UUID(uuidString: room ?? "") != nil && roomID == UUID(uuidString: room ?? "")) else { return nil }
            return .object(["id": .string(id.uuidString), "kind": .string(kind), "room": .string(name), "room_id": roomID.map { .string($0.uuidString) } ?? .null, "title": .string(title), "source_pane_id": pane.map(JSONValue.string) ?? .null])
        }
        return .array(files.compactMap { row($0.id, kind: "files", name: $0.sessionName, roomID: $0.resourceSessionID, title: $0.initialDirectory, pane: $0.sourcePaneID) }
            + browsers.compactMap { row($0.id, kind: "browser", name: $0.sessionName, roomID: $0.resourceSessionID, title: $0.title, pane: $0.sourcePaneID) }
            + simulators.compactMap { row($0.id, kind: "simulator", name: $0.sessionName, roomID: $0.resourceSessionID, title: $0.title, pane: $0.sourcePaneID) })
    }
}

extension AppCoordinator {
    package func handleHostDiagnostics(_ request: JSONRPCRequest) -> JSONRPCResponse {
        let p = request.params
        guard
            Set(p.keys).isSubset(of: request.method == "host.list" ? [] : ["host", "room"]),
            p.values.allSatisfy({ $0.stringValue != nil }) else { return .invalidParams(id: request.id, "Expected Host pair ID and optional Room name/ID.") }
        if request.method == "host.list" {
            @Dependency(DeviceNameClient.self) var deviceName
            var hosts: [JSONValue] = [.object(["id": .string("local"), "name": .string(deviceName.current()), "kind": .string("local"), "workspace_host_id": workspaceRecovery?.hostID.map { .string($0.uuidString) } ?? .null])]
            for host in settings.pairedHosts {
                let connection = viewerConnectionManager?.connection(for: host.id)
                hosts.append(.object(["id": .string(host.id), "name": .string(host.displayName), "kind": .string("paired"), "connection": .string(connection?.state.statusText ?? "Disconnected"), "host_connected": .bool(connection?.isHostConnected == true), "relay_connected": .bool(connection?.isRelayConnected == true), "has_current_snapshot": .bool(connection?.isHostConnected == true && connection?.relayClient.hasReceivedSessionState == true)]))
            }
            return .init(id: request.id, result: ["hosts": .array(hosts)])
        }
        let hostID = p["host"]?.stringValue ?? "local", room = p["room"]?.stringValue
        var result: [String: JSONValue]
        if hostID == "local" {
            let panes = HostRoomStateSnapshot.make(windowManager: windowManager, editorManager: editorSessionManager, recovery: workspaceRecovery)
            result = HostDiagnosticsCLI.workspace(panes: panes, rooms: resourceRooms.availableSessions, room: room, deadPaneIDs: workspaceRecovery?.liveState?.deadPaneIDs, knownPaneIDs: workspaceRecovery?.liveState.map { Set($0.sessions.flatMap(\.windows).flatMap(\.panes).map(\.id)) })
            result["resource_tabs"] = HostDiagnosticsCLI.resourceTabs(files: hostFileTabs.tabs, browsers: agentBrowser.sharedBrowserTabs, simulators: agentSimulator.sharedSimulatorTabs, room: room)
            result["authoritative_panes"] = .bool(HostRoomStateSnapshot.isAuthoritative(panes, tmux: tmuxService))
            result["recovery_phase"] = .string(workspaceRecovery.map { String(describing: $0.phase) } ?? "unavailable")
            result["recovery_error"] = workspaceRecovery?.error.map(JSONValue.string) ?? .null
            result["recovery_failures"] = .array((workspaceRecovery?.failures ?? []).map { .object(["id": .string($0.id.uuidString), "name": .string($0.name), "reason": .string($0.reason)]) })
            result["snapshot_source"] = .string("local_app_models")
        } else {
            guard settings.pairedHosts.contains(where: { $0.id == hostID }) else { return .invalidParams(id: request.id, "Unknown Host pair ID. Refresh hosts list.") }
            let connection = viewerConnectionManager?.connection(for: hostID), client = connection?.relayClient
            let state = client?.diagnosticSessionState
            result = HostDiagnosticsCLI.workspace(panes: state?.paneStates ?? [:], rooms: state?.independentResources?.rooms ?? [], room: room)
            result["resource_tabs"] = HostDiagnosticsCLI.resourceTabs(files: state?.fileTabs ?? [], browsers: state?.browserTabs ?? [], simulators: state?.simulatorTabs ?? [], room: room)
            result["snapshot_source"] = .string("retained_viewer_snapshot")
            result["snapshot_received_at"] = client?.diagnosticSessionStateAt.map { .string(ISO8601DateFormatter().string(from: $0)) } ?? .null
            result["has_snapshot"] = .bool(state != nil)
            result["stale"] = .bool(connection?.isHostConnected != true || client?.hasReceivedSessionState != true)
            result["authoritative_panes"] = state?.hasAuthoritativePaneSnapshot.map(JSONValue.bool) ?? .null
            result["host_connected"] = .bool(connection?.isHostConnected == true)
        }
        result["host"] = .string(hostID)
        return .init(id: request.id, result: result)
    }
}
