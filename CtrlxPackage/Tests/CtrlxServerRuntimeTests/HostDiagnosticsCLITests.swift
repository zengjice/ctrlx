@testable import CtrlxCore
import CtrlxNetworking
import Foundation
import Testing
@testable import CtrlxServerCore
@testable import CtrlxServerWorkflows
@testable import CtrlxServerRuntime

struct HostDiagnosticsCLITests {
    @Test
    func roomFiltersUseStableIDsAndDeadStatusCanRemainUnknown() {
        let room = ResourceRoom(id: UUID(), name: "ark", directory: "/work")
        let workspace = WorkspacePaneIdentity(serverID: "server", sessionID: room.id, windowID: UUID(), paneID: UUID())
        let pane = PaneState(paneId: "%1", sessionName: room.name, windowName: "diagnostic", workspaceIdentity: workspace)
        let retained = HostDiagnosticsCLI.workspace(panes: [pane.paneId: pane], rooms: [room], room: room.id.uuidString.lowercased())
        guard case let .array(panes) = retained["panes"], case let .object(value) = panes.first else { Issue.record("Stable Room ID must select the pane")
            return
        }
        #expect(value["dead"] == .null)
        let known = HostDiagnosticsCLI.workspace(panes: [pane.paneId: pane], rooms: [room], room: "ark", deadPaneIDs: [workspace.paneID])
        guard case let .array(deadPanes) = known["panes"], case let .object(dead) = deadPanes.first else { Issue.record("Expected dead pane")
            return
        }
        #expect(dead["dead"] == .bool(true))
        #expect(HostDiagnosticsCLI.workspace(panes: [pane.paneId: pane], rooms: [room], room: "other")["panes"] == .array([]))
    }

    @Test
    func resourceDiagnosticsIncludeHumanTabsWithoutPublishingControlGrants() throws {
        let room = UUID(), source = "%1"
        let file = HostFileTab(sessionName: "ark", sourcePaneID: source, initialDirectory: "/work", resourceSessionID: room)
        let browser = RemoteBrowserTab(id: UUID(), sessionName: "ark", title: "Preview", url: "https://private.example/path?token=secret", isLoading: false, isAgentOwned: false, resourceSessionID: room)
        let device = RemoteSimulatorTab(id: UUID(), sessionName: "ark", title: "iPhone", runtime: "iOS", isPrimary: true, resourceSessionID: room)
        let tabs = HostDiagnosticsCLI.resourceTabs(files: [file], browsers: [browser], simulators: [device], room: room.uuidString.lowercased())
        guard case let .array(values) = tabs else { Issue.record("Expected resource tabs")
            return
        }
        #expect(values.count == 3)
        let json = try JSONEncoder().encode(tabs)
        let text = String(decoding: json, as: UTF8.self)
        #expect(!text.contains("token=secret") && !text.contains("grant"))
    }
}
