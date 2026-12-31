import CtrlxServerCore
import Foundation

package enum WorkspaceRecoveryTestFixture {
    package static func snapshot() -> WorkspaceRecoverySnapshot {
        let pane = WorkspaceRecoveryPane(id: UUID(), runtimeID: "%1", directory: "/tmp")
        let window = WorkspaceRecoveryWindow(
            id: UUID(), runtimeID: "@1", index: 0, name: "terminal", selectedPaneID: pane.id,
            layout: .pane(pane.id, width: 120, height: 40), panes: [pane]
        )
        let session = WorkspaceRecoverySession(id: UUID(), runtimeID: "$1", name: "project", selectedWindowID: window.id, windows: [window])
        return WorkspaceRecoverySnapshot(hostID: UUID(), bootID: "boot-a", serverID: "server-a", sessions: [session])
    }
}
