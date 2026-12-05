import CtrlxCommon
import CtrlxNetworking
import SwiftUI

enum TerminalViewportInteraction: Sendable {
    case focus
    case contentClick

    func requestFit(_ fit: inout TerminalTabFit, target: TerminalTabFit.Target, measuredRequest: ResizeTmuxPane) {
        switch self {
        case .focus: fit.requestAfterViewportChange(target, measuredRequest: measuredRequest)
        // Another client can resize tmux without changing this Mac's viewport.
        case .contentClick: fit.request(target)
        }
    }
}

private struct TerminalViewportInteractionActionKey: EnvironmentKey {
    static let defaultValue: (@MainActor (_ hostID: String?, _ paneID: String, _ interaction: TerminalViewportInteraction) -> Void)? = nil
}

extension EnvironmentValues {
    var terminalViewportInteraction: (@MainActor (_ hostID: String?, _ paneID: String, _ interaction: TerminalViewportInteraction) -> Void)? {
        get { self[TerminalViewportInteractionActionKey.self] }
        set { self[TerminalViewportInteractionActionKey.self] = newValue }
    }
}
