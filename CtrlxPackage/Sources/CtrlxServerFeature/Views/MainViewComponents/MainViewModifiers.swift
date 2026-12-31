import CtrlxCommon
import CtrlxNetworking
import CtrlxServerCore
import CtrlxServerRuntime
import CtrlxServerWorkflows
import SwiftUI

/// Isolates `@Observable` reads inside `content()` into a dedicated SwiftUI
/// `DynamicBody` subgraph so high-frequency updates do not invalidate parent views.
struct ObservationScope<Content: View>: View {
    private let content: () -> Content

    init(@ViewBuilder content: @escaping () -> Content) {
        self.content = content
    }

    var body: some View {
        content()
    }
}

/// Isolates `@Observable` reads used to construct a modifier so changes only
/// invalidate this modifier node instead of the enclosing `MainView.body`.
struct ObservedModifierScope<Modifier: ViewModifier>: ViewModifier {
    private let makeModifier: () -> Modifier

    init(_ makeModifier: @escaping () -> Modifier) {
        self.makeModifier = makeModifier
    }

    func body(content: Content) -> some View {
        content.modifier(makeModifier())
    }
}

struct NavigationTitleModifier: ViewModifier {
    let title: () -> String

    func body(content: Content) -> some View {
        content.navigationTitle(title())
    }
}

struct BrowserAnnotationContextModifier: ViewModifier {
    let context: () -> BrowserAnnotationContext?

    func body(content: Content) -> some View {
        content.environment(\.browserAnnotationContext, context())
    }
}

struct ObservedChangeModifier<Value: Equatable>: ViewModifier {
    let value: () -> Value
    let initial: Bool
    let action: (Value, Value) -> Void

    init(
        value: @escaping () -> Value,
        initial: Bool = false,
        action: @escaping (Value, Value) -> Void
    ) {
        self.value = value
        self.initial = initial
        self.action = action
    }

    func body(content: Content) -> some View {
        content.onChange(of: value(), initial: initial, action)
    }
}

/// Keeps menu routing scene-local, including when several workbenches are visible.
struct MenuCommandsModifier: ViewModifier {
    let onOpenContentSearch: @MainActor () -> Void
    let tabCount: Int
    let canSelectAdjacentTab: Bool
    let onSelectTabAtIndex: @MainActor (Int) -> Void
    let onSelectPreviousTab: @MainActor () -> Void
    let onSelectNextTab: @MainActor () -> Void
    let onSelectPreviousRoom: @MainActor () -> Void
    let onSelectNextRoom: @MainActor () -> Void
    let onNewLocalRoom: @MainActor () -> Void
    let onNewTab: (@MainActor () -> Void)?
    let onNewTerminal: (@MainActor () -> Void)?
    let onFork: (@MainActor () -> Void)?
    let onSwitchRoom: (@MainActor () -> Void)?
    let onToggleVoiceInput: (@MainActor () -> Void)?
    let allowsRoomNavigation: Bool
    var onNewAgentNote: (@MainActor () -> Void)? = nil
    var onShowAgentNotes: (@MainActor () -> Void)? = nil
    var onShowWorkflows: (@MainActor () -> Void)? = nil
    var reloadsBrowser = false
    var allowsRoomContentActions = true

    func body(content: Content) -> some View {
        content
            .focusedSceneValue(\.workbenchMenuActions, WorkbenchMenuActions(
                openContentSearch: onOpenContentSearch,
                tabCount: tabCount,
                canSelectAdjacentTab: canSelectAdjacentTab,
                selectTabAtIndex: onSelectTabAtIndex,
                selectPreviousTab: onSelectPreviousTab,
                selectNextTab: onSelectNextTab,
                selectPreviousRoom: allowsRoomNavigation ? onSelectPreviousRoom : nil,
                selectNextRoom: allowsRoomNavigation ? onSelectNextRoom : nil,
                newLocalRoom: allowsRoomNavigation ? onNewLocalRoom : nil,
                newTab: onNewTab,
                newTerminal: onNewTerminal,
                fork: onFork,
                switchRoom: onSwitchRoom,
                toggleVoiceInput: onToggleVoiceInput,
                newAgentNote: onNewAgentNote,
                showAgentNotes: onShowAgentNotes,
                showWorkflows: onShowWorkflows,
                reloadsBrowser: reloadsBrowser,
                allowsRoomContentActions: allowsRoomContentActions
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
struct RemoteRoomStructureModifier: ViewModifier {
    let structure: RemoteRoomStructure
    var browserCatalogs: [String: [RemoteBrowserTab]] = [:]
    var simulatorCatalogs: [String: [RemoteSimulatorTab]] = [:]
    var selection: RemoteRoomSelection?
    let onRename: (String, RoomRenameMapping) -> Void
    let onSyncBrowserTabs: () -> Void
    let onPrune: () -> Void

    private struct Snapshot: Equatable {
        let structure: RemoteRoomStructure
        let browserCatalogs: [String: [RemoteBrowserTab]]
        let simulatorCatalogs: [String: [RemoteSimulatorTab]]
        let selection: RemoteRoomSelection?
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
    let session: SidebarRoomSelection?
    let layout: SharedTerminalLayout?
    let pendingPaneSelectionID: UUID?
    var isPaneSelectionReady = true
    let onLayoutChanged: (SidebarRoomSelection?) -> Void
    let onSelectPane: (SidebarRoomSelection?, UUID) -> Void
    let onDisappear: () -> Void

    private struct Snapshot: Equatable {
        let session: SidebarRoomSelection?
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
struct PendingArchiveNoteTarget: Identifiable {
    let id = UUID()
    let title: String
    let onConfirm: (String?) -> Void
}

struct PendingArchiveCloseFailure: Identifiable {
    let id = UUID()
    let message: String
    let target: CloseConfirmation.Target
    let sourceToken: WorkspaceRoomSourceToken?

    init(message: String, target: CloseConfirmation.Target, sourceToken: WorkspaceRoomSourceToken? = nil) {
        self.message = message
        self.target = target
        self.sourceToken = sourceToken
    }
}

struct AlertsModifier: ViewModifier {
    @Binding var attachError: String?
    @Binding var hookTrustMessage: String?
    @Binding var closeConfirmation: CloseConfirmation?
    @Binding var logoutConfirmation: AgentLogoutConfirmation?
    @Binding var pendingArchiveNoteTarget: PendingArchiveNoteTarget?
    @Binding var pendingArchiveCloseFailure: PendingArchiveCloseFailure?
    let onPerformClose: (CloseConfirmation) -> Void
    let onCloseWithoutArchiving: (PendingArchiveCloseFailure) -> Void

    init(
        attachError: Binding<String?>,
        hookTrustMessage: Binding<String?>,
        closeConfirmation: Binding<CloseConfirmation?>,
        logoutConfirmation: Binding<AgentLogoutConfirmation?>,
        pendingArchiveNoteTarget: Binding<PendingArchiveNoteTarget?> = .constant(nil),
        pendingArchiveCloseFailure: Binding<PendingArchiveCloseFailure?> = .constant(nil),
        onPerformClose: @escaping (CloseConfirmation) -> Void,
        onCloseWithoutArchiving: @escaping (PendingArchiveCloseFailure) -> Void = { _ in }
    ) {
        self._attachError = attachError
        self._hookTrustMessage = hookTrustMessage
        self._closeConfirmation = closeConfirmation
        self._logoutConfirmation = logoutConfirmation
        self._pendingArchiveNoteTarget = pendingArchiveNoteTarget
        self._pendingArchiveCloseFailure = pendingArchiveCloseFailure
        self.onPerformClose = onPerformClose
        self.onCloseWithoutArchiving = onCloseWithoutArchiving
    }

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
                    primaryButton: .destructive(Text(confirmation.closesLastWindow ? "Close Folder" : "Close Anyway")) {
                        onPerformClose(confirmation)
                    },
                    secondaryButton: .cancel()
                )
            }
            .alert(
                "Could Not Archive Agent Tab",
                isPresented: Binding(
                    get: { pendingArchiveCloseFailure != nil },
                    set: {
                        if !$0 {
                            pendingArchiveCloseFailure = nil
                        }
                    }
                ),
                presenting: pendingArchiveCloseFailure
            ) { failure in
                Button("Close without Archiving", role: .destructive) {
                    pendingArchiveCloseFailure = nil
                    onCloseWithoutArchiving(failure)
                }
                Button("Keep Open", role: .cancel) {
                    pendingArchiveCloseFailure = nil
                }
            } message: { failure in
                Text("\(failure.message)\n\nThe tab was kept open so no conversation is lost. You can close it without archiving.")
            }
            .sheet(item: $pendingArchiveNoteTarget) { request in
                ArchiveWithNoteSheet(
                    title: request.title,
                    onConfirm: { note in
                        pendingArchiveNoteTarget = nil
                        request.onConfirm(note)
                    },
                    onCancel: {
                        pendingArchiveNoteTarget = nil
                    }
                )
            }
            .agentLogoutConfirmation($logoutConfirmation)
    }
}
