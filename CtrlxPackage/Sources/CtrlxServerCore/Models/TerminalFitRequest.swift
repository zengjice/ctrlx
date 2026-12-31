import CtrlxCore
import CtrlxNetworking

/// Captures routing and dimensions before asynchronous Fit execution can change the selection.
package struct TerminalFitRequest {
    package let hostID: String?
    package let sessionName: String
    package let windowTarget: String
    package let columns: Int
    package let rows: Int
    package var workspaceScope: WorkspaceIdentityScope?
    package var inputBinding: ViewerWorkspaceInputBinding?
    package var workspacePane: WorkspacePaneIdentity?

    package init(
        hostID: String?,
        sessionName: String,
        windowTarget: String,
        columns: Int,
        rows: Int,
        workspaceScope: WorkspaceIdentityScope? = nil,
        inputBinding: ViewerWorkspaceInputBinding? = nil,
        workspacePane: WorkspacePaneIdentity? = nil
    ) {
        self.hostID = hostID
        self.sessionName = sessionName
        self.windowTarget = windowTarget
        self.columns = columns
        self.rows = rows
        self.workspaceScope = workspaceScope
        self.inputBinding = inputBinding
        self.workspacePane = workspacePane
    }

    package var target: TerminalTabFit.Target {
        .init(hostID: hostID, sessionName: sessionName, windowID: windowTarget)
    }

    package var resize: ResizeTmuxPane {
        .init(width: columns, height: rows, userInitiated: true)
    }

    @MainActor
    package static func perform(
        _ requests: [Self],
        isCurrent: (Self) -> Bool = { _ in true },
        willStart: (Self) -> Void,
        resize: (Self) async throws -> Void,
        didSucceed: (Self) -> Void
    ) async throws {
        // Invalidate the whole plan: an early failure also leaves later targets unfitted.
        for request in requests where isCurrent(request) {
            willStart(request)
        }
        for request in requests where isCurrent(request) {
            do { try await resize(request) }
            catch {
                guard isCurrent(request) else { continue }
                throw error
            }
            guard isCurrent(request) else { continue }
            didSucceed(request)
        }
    }
}
