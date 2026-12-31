import CtrlxServerCore
import CtrlxCommon
import CtrlxNetworking
import Dependencies
import SwiftUI

/// Observe live status inside the always-mounted label, not the app's Scene body.
@MainActor
public struct MenuBarStatusLabel: View {
    private let windowManager: MirrorWindowManager
    private let remoteStore: RoomStore?
    private let dashboard: DashboardStore

    @Dependency(DockIconService.self) private var dockIconService

    public init(windowManager: MirrorWindowManager, remoteStore: RoomStore?, dashboard: DashboardStore) {
        self.windowManager = windowManager
        self.remoteStore = remoteStore
        self.dashboard = dashboard
    }

    public var body: some View {
        let pendingCount = windowManager.pendingSessionCount + (remoteStore?.pendingSessionCount ?? 0)
        MenuBarLabel(pendingCount: pendingCount, lowQuotaCount: dashboard.lowQuotaCount)
            .onChange(of: pendingCount, initial: true) { _, count in
                // Keep the service's activation-policy badge restoration.
                dockIconService.setBadgeCount(count)
            }
    }
}
