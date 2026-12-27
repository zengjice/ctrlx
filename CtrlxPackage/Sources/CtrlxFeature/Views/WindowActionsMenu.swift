#if os(iOS)
    import CtrlxCommon
    import SwiftUI

    /// A compact native menu shared by Terminal and Chat.
    struct WindowActionsMenu: View, Equatable {
        let state: WindowTabMenuState
        let windowActions: WindowTabActions
        let trustHooks: @MainActor () -> Void
        let copyText: @MainActor () -> Void
        let setMouseReporting: @MainActor (Bool) -> Void
        let setYoloMode: @MainActor (Bool) -> Void
        let showSessionInfo: @MainActor () -> Void
        let choose: @MainActor (@escaping @MainActor () -> Void) -> Void
        let fit: @MainActor () -> Void

        nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.state == rhs.state
        }

        var body: some View {
            Group {
                if state.panes.contains(where: { $0.pluginID != nil }) {
                    Section { windowActions.agentSessionActions }
                }
                if !state.isChat {
                    Section {
                        if state.focusedPaneID != nil {
                            touchModeMenu
                        }
                        Button { choose(fit) } label: { Label("Fit Terminal to Screen", symbol: .arrowUpLeftAndArrowDownRight) }
                            .disabled(!state.canFit)
                    }
                }
                if state.hasActiveSession {
                    Section {
                        Button {
                            let enabled = !state.isYoloModeEnabled
                            choose { setYoloMode(enabled) }
                        } label: {
                            Label(state.isYoloModeEnabled ? "Disable Yolo Mode" : "Enable Yolo Mode", symbol: .bolt)
                        }
                        Button { choose(showSessionInfo) } label: {
                            Label("Agent Info", symbol: .infoCircle)
                        }
                    }
                }
                Section { windowActions }
                if !state.isChat || state.showsHookTrust {
                    Section {
                        if !state.isChat {
                            Button { choose(copyText) } label: {
                                Label("Copy Terminal Text", symbol: .docOnClipboard)
                            }.disabled(!state.canCopy)
                        }
                        if state.showsHookTrust {
                            Button { choose(trustHooks) } label: {
                                Label(AgentHookTrustMenu.title, symbol: .shield)
                            }
                            .disabled(!state.canTrustHooks)
                            .accessibilityHint(AgentHookTrustMenu.explanation)
                            .accessibilityIdentifier("trust-all-pending-hooks")
                        }
                    }
                }
                Section {
                    windowActions.renameTabAction
                    windowActions.closeTabAction
                }
            }
            .accessibilityIdentifier("window-actions-panel")
        }

        private var touchModeMenu: some View {
            Menu {
                Picker("Touch Mode", selection: Binding(get: { state.sendsMouseEvents }, set: { enabled in
                    choose { setMouseReporting(enabled) }
                })) {
                    Text("Select Text").tag(false)
                    Text("Send Mouse Events").tag(true)
                }
                .pickerStyle(.inline)
            } label: {
                Label("Touch Mode", symbol: .handDraw)
            }
            .accessibilityHint("Controls whether double and triple taps select text or send mouse events.")
            .accessibilityIdentifier("terminal-touch-mode")
        }
    }
#endif
