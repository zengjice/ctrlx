#if os(macOS)
    import CtrlxNetworking
    import SwiftUI

    public extension AgentHookTrustMenu {
        @MainActor
        static func items(panes: [PaneState], isEnabled: Bool, approve: ((PaneState) -> Void)?) -> [ContextMenuItem] {
            guard let approve else { return [] }
            let sources = panes.filter { $0.agentSession?.pluginID == "codex" }
            guard let first = sources.first else { return [] }
            if sources.count == 1 {
                return [.button(title: title, symbol: .shield, isEnabled: isEnabled && isReady(first), accessibilityLabel: "\(title). \(explanation)") { approve(first) }]
            }
            return [.submenu(title: title, symbol: .shield, isEnabled: isEnabled, items: sources.map { pane in
                .button(title: "\(pane.windowName) · \(pane.paneId)", isEnabled: isReady(pane), accessibilityLabel: explanation) { approve(pane) }
            })]
        }
    }
#endif
