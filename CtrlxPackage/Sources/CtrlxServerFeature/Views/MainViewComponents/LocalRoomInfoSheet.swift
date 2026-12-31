import CtrlxServerCore
import CtrlxCommon
import CtrlxNetworking
import SwiftUI

/// Host-scoped identity for the Agent whose live information is displayed.
struct RoomInfoSheetTarget: Identifiable {
    let paneID: String
    var hostID: String?
    var id: String {
        "\(hostID ?? "local"):\(paneID)"
    }
}

/// The macOS "Agent Info" sheet — the desktop counterpart to the iOS detail
/// popover. Right-clicking a local session and choosing "Agent Info" presents
/// this; it renders the shared ``SessionInfoView`` (recap card, identity, OTEL
/// usage breakdown) with a title bar + Done button for the windowed context.
///
/// Reads the local pane or the Host-scoped Viewer store, so tokens, cost and
/// the recap keep updating while the sheet stays open. If the pane ends
/// while open, ``SessionInfoView`` falls back to its "Session Not Found" state.
struct LocalRoomInfoSheet: View {
    @Environment(MirrorWindowManager.self) private var windowManager

    var remoteStore: RoomStore?
    var hostID: String?
    let paneId: String
    let onDone: () -> Void

    private var paneState: PaneState? {
        if let hostID {
            return remoteStore?.paneState(for: paneId, hostId: hostID)
        }
        return windowManager.paneStates[paneId]
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Agent Info")
                    .font(.headline)
                Spacer()
                Button("Done", action: onDone)
                    .keyboardShortcut(.defaultAction)
            }
            .padding()

            Divider()

            SessionInfoView(
                session: paneState?.agentSession,
                paneId: paneId,
                isPaneActive: paneState?.isActive ?? false,
                telemetry: paneState?.telemetry,
                permissionMode: paneState?.permissionMode,
                permissionModeTrigger: paneState?.permissionModeTrigger,
                recap: paneState?.recap
            )
        }
        .frame(width: 380, height: 480)
        .accessibilityIdentifier("session-info-sheet")
    }
}
