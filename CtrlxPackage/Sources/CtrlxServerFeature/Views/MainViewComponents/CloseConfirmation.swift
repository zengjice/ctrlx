import CtrlxCommon
import CtrlxNetworking
import CtrlxServerCore
import CtrlxServerWorkflows
import Foundation

struct CloseConfirmation: Identifiable {
    let id = UUID()
    enum Target {
        case resourceRoom(ResourceRoom, hostID: String?, confirmedPaneIDs: [String])
        case session(String, identity: WorkspacePaneIdentity, confirmedPaneIDs: [String])
        case window(LocalTmuxWindow, identity: WorkspacePaneIdentity)
        case pane(paneID: String, window: LocalTmuxWindow, identity: WorkspacePaneIdentity, workspaceRoomID: UUID? = nil)
        case remoteWindow(TmuxWindow, hostId: String, binding: ViewerWorkspaceInputBinding)
        case remotePane(paneID: String, window: TmuxWindow, hostId: String, binding: ViewerWorkspaceInputBinding, workspaceRoomID: UUID? = nil)
        case remoteSession(sessionName: String, hostId: String, binding: ViewerWorkspaceInputBinding, confirmedPaneIDs: [String])
    }

    let target: Target
    let runningProcesses: [RunningProcessInfo]
    let closesLastWindow: Bool
    let skipArchive: Bool
    let archiveNote: String?
    let sourceToken: WorkspaceRoomSourceToken?

    /// Create from local TmuxService processes
    init(
        target: Target,
        localProcesses: [TmuxService.RunningProcess],
        closesLastWindow: Bool = false,
        skipArchive: Bool = false,
        archiveNote: String? = nil,
        sourceToken: WorkspaceRoomSourceToken? = nil
    ) {
        self.target = target
        self.closesLastWindow = closesLastWindow
        self.skipArchive = skipArchive
        self.archiveNote = archiveNote
        self.sourceToken = sourceToken
        self.runningProcesses = localProcesses.map {
            RunningProcessInfo(paneIndex: $0.paneIndex, name: $0.name, isForeground: $0.isForeground)
        }
    }

    /// Create from remote RunningProcessInfo (already in wire format)
    init(
        target: Target,
        runningProcesses: [RunningProcessInfo],
        closesLastWindow: Bool = false,
        skipArchive: Bool = false,
        archiveNote: String? = nil,
        sourceToken: WorkspaceRoomSourceToken? = nil
    ) {
        self.target = target
        self.closesLastWindow = closesLastWindow
        self.skipArchive = skipArchive
        self.archiveNote = archiveNote
        self.sourceToken = sourceToken
        self.runningProcesses = runningProcesses
    }

    var title: String {
        switch target {
        case .resourceRoom,
             .session,
             .remoteSession: "Close Folder?"
        case .window,
             .pane,
             .remoteWindow,
             .remotePane: "Close Tab?"
        }
    }

    var targetName: String {
        switch target {
        case let .resourceRoom(session, _, _): session.name
        case let .session(name, _, _): name
        case let .window(window, _): windowTabLabel(windowName: window.windowName, windowIndex: window.windowIndex)
        case let .pane(_, window, _, _): windowTabLabel(windowName: window.windowName, windowIndex: window.windowIndex)
        case let .remoteWindow(window, _, _): windowTabLabel(windowName: window.windowName, windowIndex: window.windowIndex)
        case let .remotePane(_, window, _, _, _): windowTabLabel(windowName: window.windowName, windowIndex: window.windowIndex)
        case let .remoteSession(name, _, _, _): name
        }
    }

    var message: String {
        if case .resourceRoom = target {
            return "Close this folder and all of its terminal, Files, Browser and iOS Simulator tabs?"
        }
        let grouped = Dictionary(grouping: runningProcesses) { $0.paneIndex }
        let descriptions = grouped.sorted(by: { $0.key < $1.key }).map { paneIndex, processes in
            let names = Set(processes.map(\.name)).sorted().joined(separator: ", ")
            return "Terminal \(paneIndex): \(names)"
        }
        let processes = "The following processes are still running:\n\(descriptions.joined(separator: "\n"))"
        guard closesLastWindow else { return processes }
        let warning = "This is the last terminal tab. Closing it will close the entire folder."
        return runningProcesses.isEmpty ? warning : "\(warning)\n\n\(processes)"
    }
}
