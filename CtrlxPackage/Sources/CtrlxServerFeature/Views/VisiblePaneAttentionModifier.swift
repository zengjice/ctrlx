import CtrlxServerCore
import CtrlxServerRuntime
import AppKit
import CtrlxCommon
import CtrlxNetworking
import Dependencies
import SwiftUI

/// Installed on each rendered terminal tile, including the right split and
/// fallback layouts. File/browser tabs have no tile and therefore no reader.
struct VisiblePaneAttentionModifier: ViewModifier {
    let paneId: String
    var connection: ViewerConnection?
    var overrideWindowSnapshot: LocalAttentionWindowSnapshot?
    var isAppActive: @MainActor () -> Bool = { NSApp?.isActive == true }

    @Environment(\.agentChatTerminalVisible) private var terminalVisible
    @Environment(\.isRoomWorkspaceVisible) private var isRoomWorkspaceVisible
    @Environment(AppCoordinator.self) private var coordinator
    @Dependency(LocalUserPresenceClient.self) private var userPresence

    private var isEffectivelyVisible: Bool {
        terminalVisible && isRoomWorkspaceVisible
    }

    @State private var isVisible = false
    @State private var windowSnapshot = LocalAttentionWindowSnapshot.inactive
    @State private var visibilityToken = UUID()

    private var effectiveWindowSnapshot: LocalAttentionWindowSnapshot {
        overrideWindowSnapshot ?? windowSnapshot
    }

    private var target: VisiblePaneAttention {
        if let connection {
            .remote(hostId: connection.id, paneId: paneId)
        } else {
            .local(paneId: paneId)
        }
    }

    private var currentState: AgentState? {
        target.state(
            windowManager: coordinator.windowManager,
            remoteStore: coordinator.remoteRoomStore
        )
    }

    private var hasUnreadCompletion: Bool {
        if case .doneWorking = currentState {
            return true
        }
        return false
    }

    private var canAcknowledge: Bool {
        guard let connection else { return true }
        return connection.isRelayConnected && connection.isHostConnected
    }

    private struct PresenceRecoveryKey: Equatable {
        let target: VisiblePaneAttention
        let screenNumber: CGDirectDisplayID?
    }

    /// Keying the recovery task on the active tile target and display ensures
    /// switching directly between two unread panes while away restarts the task
    /// with fresh value captures.
    private var presenceRecoveryKey: PresenceRecoveryKey? {
        guard
            isVisible,
            isEffectivelyVisible,
            effectiveWindowSnapshot.isActivelyFocusedAndVisible,
            canAcknowledge,
            hasUnreadCompletion else { return nil }
        return PresenceRecoveryKey(
            target: target,
            screenNumber: effectiveWindowSnapshot.screenNumber
        )
    }

    func body(content: Content) -> some View {
        content
            .background {
                if overrideWindowSnapshot == nil {
                    LocalAttentionWindowObserver(
                        onImmediate: { snapshot in
                            updateVisibleLocalRegistration(using: snapshot)
                        },
                        onChange: { snapshot in
                            if windowSnapshot != snapshot {
                                windowSnapshot = snapshot
                            }
                            updateVisibleLocalRegistration(using: snapshot)
                            markHandledIfActive(using: snapshot)
                        }
                    )
                }
            }
            .task {
                guard !Task.isCancelled else { return }
                isVisible = true
                updateVisibleLocalRegistration()
                markHandledIfActive()
            }
            .task(id: presenceRecoveryKey) {
                guard presenceRecoveryKey != nil else { return }
                if markHandledIfActive() {
                    return
                }
                for await _ in userPresence.presenceRecoveryEvents() {
                    guard !Task.isCancelled else { return }
                    if markHandledIfActive() || presenceRecoveryKey == nil {
                        return
                    }
                }
            }
            .onDisappear {
                isVisible = false
                coordinator.windowManager.setVisibleLocalAttentionPane(nil, for: visibilityToken)
            }
            .onChange(of: target) {
                updateVisibleLocalRegistration()
                markHandledIfActive()
            }
            .onChange(of: currentState) { markHandledIfActive() }
            .onChange(of: isEffectivelyVisible) {
                updateVisibleLocalRegistration()
                markHandledIfActive()
            }
            .onChange(of: canAcknowledge) { markHandledIfActive() }
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                markHandledIfActive()
            }
    }

    private func updateVisibleLocalRegistration(using snapshot: LocalAttentionWindowSnapshot? = nil) {
        let currentSnapshot = snapshot ?? effectiveWindowSnapshot
        let activelyFocused = connection == nil && isVisible && isEffectivelyVisible && currentSnapshot.isActivelyFocusedAndVisible
        coordinator.windowManager.setVisibleLocalAttentionPane(
            activelyFocused ? paneId : nil,
            for: visibilityToken,
            screenNumber: activelyFocused ? currentSnapshot.screenNumber : nil
        )
    }

    @discardableResult
    private func markHandledIfActive(using snapshot: LocalAttentionWindowSnapshot? = nil) -> Bool {
        let currentSnapshot = snapshot ?? effectiveWindowSnapshot
        guard
            isEffectivelyVisible,
            currentSnapshot.isActivelyFocusedAndVisible,
            canAcknowledge,
            userPresence.isUserPresent(screenNumber: currentSnapshot.screenNumber),
            target.markHandledIfNeeded(
                isVisible: isVisible,
                isAppActive: isAppActive(),
                windowManager: coordinator.windowManager,
                remoteStore: coordinator.remoteRoomStore
            ) else { return false }

        // The acknowledgement has been accepted. Its synchronization must
        // finish even if the user switches tabs and tears down this tile.
        let binding = connection?.relayClient.workspaceInputState.binding(paneID: paneId)
        Task {
            if let connection {
                if case let .failure(error) = await connection.sendCommand(MarkHandled(), paneId: paneId, inputBinding: binding) {
                    print("Failed to mark remote pane \(paneId) handled on \(connection.id): \(error)")
                }
            } else {
                await coordinator.connectedViewerManager?.pushSessionStateToAll()
                await coordinator.broadcastBadgeDecreaseIfNeeded()
            }
        }
        return true
    }
}
