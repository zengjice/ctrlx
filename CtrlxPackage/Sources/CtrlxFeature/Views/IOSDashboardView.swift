#if os(iOS)
    import CtrlxCommon
    import SwiftUI

    @MainActor
    struct IOSDashboardView: View {
        let openSession: (String, String) -> Void
        @Environment(RoomStore.self) private var roomStore
        @Environment(ViewerConnectionManager.self) private var connectionManager
        @Environment(IOSSettings.self) private var settings
        @Environment(DashboardStore.self) private var dashboardStore
        @Environment(\.dismiss) private var dismiss

        var body: some View {
            DashboardView(store: dashboardStore, endpoints: endpoints, sessions: sessions, openSession: { host, session in
                openSession(host, session)
                dismiss()
            }, close: { dismiss() })
        }

        private func endpoints() -> [DashboardEndpoint] {
            settings.pairedHosts.map { host in
                DashboardEndpoint.remote(host, manager: connectionManager, usage: roomStore.usageOverview(for: host.id))
            }
        }

        private func sessions(_ host: String) -> [DashboardRoomLink] {
            roomStore.rooms(for: host).map { DashboardRoomLink(id: $0.sessionName, title: $0.sessionName) }
        }
    }
#endif
