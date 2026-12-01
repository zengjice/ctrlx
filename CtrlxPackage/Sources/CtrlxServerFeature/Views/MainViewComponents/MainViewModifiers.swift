import CtrlxCommon
import CtrlxNetworking
import SwiftUI

/// Keeps menu routing scene-local, including when several workbenches are visible.
struct MenuCommandsModifier: ViewModifier {
    let onOpenContentSearch: @MainActor () -> Void
    let tabCount: Int
    let canSelectAdjacentTab: Bool
    let onSelectTabAtIndex: @MainActor (Int) -> Void
    let onSelectPreviousTab: @MainActor () -> Void
    let onSelectNextTab: @MainActor () -> Void
    let onSelectPreviousSession: @MainActor () -> Void
    let onSelectNextSession: @MainActor () -> Void
    let onNewLocalSession: @MainActor () -> Void
    let onNewTerminal: (@MainActor () -> Void)?
    let onFork: (@MainActor () -> Void)?
    let onSwitchSession: (@MainActor () -> Void)?
    let onToggleVoiceInput: (@MainActor () -> Void)?
    let allowsSessionNavigation: Bool
    var onNewAgentNote: (@MainActor () -> Void)? = nil
    var onShowAgentNotes: (@MainActor () -> Void)? = nil

    func body(content: Content) -> some View {
        content
            .focusedSceneValue(\.workbenchMenuActions, WorkbenchMenuActions(
                openContentSearch: onOpenContentSearch,
                tabCount: tabCount,
                canSelectAdjacentTab: canSelectAdjacentTab,
                selectTabAtIndex: onSelectTabAtIndex,
                selectPreviousTab: onSelectPreviousTab,
                selectNextTab: onSelectNextTab,
                selectPreviousSession: allowsSessionNavigation ? onSelectPreviousSession : nil,
                selectNextSession: allowsSessionNavigation ? onSelectNextSession : nil,
                newLocalSession: allowsSessionNavigation ? onNewLocalSession : nil,
                newTerminal: onNewTerminal,
                fork: onFork,
                switchSession: onSwitchSession,
                toggleVoiceInput: onToggleVoiceInput,
                newAgentNote: onNewAgentNote,
                showAgentNotes: onShowAgentNotes
            ))
    }
}

/// Publishes a logical terminal layout when the split is toggled, its divider
/// moves, or the selected right-side terminal changes. Terminal dimensions are
/// deliberately absent: only the explicit resize-to-fit button may change them.
/// Kept outside `MainView.body` to stay inside SwiftUI's type-checker budget.
struct SharedTerminalLayoutSyncModifier<Signal: Equatable>: ViewModifier {
    let splitSignal: Signal?
    let onSplitChanged: () -> Void

    func body(content: Content) -> some View {
        content.onChange(of: splitSignal) { _, _ in
            onSplitChanged()
        }
    }
}

/// One observer orders rename, catalog reconciliation and pruning for every scene.
struct RemoteSessionStructureModifier: ViewModifier {
    let structure: RemoteSessionStructure
    var browserCatalogs: [String: [RemoteBrowserTab]] = [:]
    var simulatorCatalogs: [String: [RemoteSimulatorTab]] = [:]
    var selection: RemoteSessionSelection?
    let onRename: (String, SessionRenameMapping) -> Void
    let onSyncBrowserTabs: () -> Void
    let onPrune: () -> Void

    private struct Snapshot: Equatable {
        let structure: RemoteSessionStructure
        let browserCatalogs: [String: [RemoteBrowserTab]]
        let simulatorCatalogs: [String: [RemoteSimulatorTab]]
        let selection: RemoteSessionSelection?
    }

    func body(content: Content) -> some View {
        content.onChange(of: Snapshot(structure: structure, browserCatalogs: browserCatalogs, simulatorCatalogs: simulatorCatalogs, selection: selection), initial: true) { previous, current in
            for rename in current.structure.renames(from: previous.structure) {
                onRename(rename.hostID, rename.mapping)
            }
            onSyncBrowserTabs()
            if previous.structure != current.structure {
                onPrune()
            }
        }
    }
}

/// Session changes and Host layouts must settle before consuming a notification
/// target. Separate observers can otherwise restore the old tab after navigation.
struct SharedTerminalLayoutObserversModifier: ViewModifier {
    let session: SidebarSessionSelection?
    let layout: SharedTerminalLayout?
    let pendingPaneSelectionID: UUID?
    var isPaneSelectionReady = true
    let onLayoutChanged: (SidebarSessionSelection?) -> Void
    let onSelectPane: (SidebarSessionSelection?, UUID) -> Void
    let onDisappear: () -> Void

    private struct Snapshot: Equatable {
        let session: SidebarSessionSelection?
        let layout: SharedTerminalLayout?
        let pendingPaneSelectionID: UUID?
        let isPaneSelectionReady: Bool
    }

    func body(content: Content) -> some View {
        content
            .onChange(of: Snapshot(session: session, layout: layout, pendingPaneSelectionID: pendingPaneSelectionID, isPaneSelectionReady: isPaneSelectionReady), initial: true) { previous, current in
                // Equal snapshots are the initial callback. Consuming a request
                // changes only its ID and must not reapply the preceding layout.
                if previous == current || previous.session != current.session || previous.layout != current.layout {
                    onLayoutChanged(current.session)
                }
                if current.isPaneSelectionReady, let id = current.pendingPaneSelectionID {
                    onSelectPane(current.session, id)
                }
            }
            .onDisappear {
                onDisappear()
            }
    }
}

/// Hosts the transient error alert and the close-confirmation alert. Editor
/// launch failures are routed through here as well so the two alert
/// affordances stay co-located.
struct AlertsModifier: ViewModifier {
    @Binding var attachError: String?
    @Binding var hookTrustMessage: String?
    @Binding var closeConfirmation: CloseConfirmation?
    @Binding var logoutConfirmation: AgentLogoutConfirmation?
    let onPerformClose: (CloseConfirmation.Target) -> Void

    func body(content: Content) -> some View {
        content
            // Routed through here so editor-launch failures surface via the
            // same alert affordance as other transient errors. Defined inside
            // the existing alerts modifier (rather than as a new chained
            // `.onReceive` in `MainView.body`) to keep the body's modifier
            // chain inside SwiftUI's type-checker budget.
            .onReceive(NotificationCenter.default.publisher(for: .editorLaunchFailed)) { notification in
                if let message = notification.userInfo?[editorLaunchFailedMessageKey] as? String {
                    attachError = message
                }
            }
            .alert("Terminal Error", isPresented: .init(
                get: { attachError != nil },
                set: {
                    if !$0 {
                        attachError = nil
                    }
                }
            )) {
                Button("OK") { attachError = nil }
            } message: {
                if let error = attachError {
                    Text(error)
                }
            }
            .alert("Hook Approval", isPresented: .init(
                get: { hookTrustMessage != nil },
                set: {
                    if !$0 {
                        hookTrustMessage = nil
                    }
                }
            )) {
                Button("OK") { hookTrustMessage = nil }
            } message: {
                if let hookTrustMessage {
                    Text(hookTrustMessage)
                }
            }
            .alert(item: $closeConfirmation) { confirmation in
                Alert(
                    title: Text(confirmation.title),
                    message: Text(confirmation.message),
                    primaryButton: .destructive(Text(confirmation.closesLastWindow ? "Close Session" : "Close Anyway")) {
                        onPerformClose(confirmation.target)
                    },
                    secondaryButton: .cancel()
                )
            }
            .agentLogoutConfirmation($logoutConfirmation)
    }
}
