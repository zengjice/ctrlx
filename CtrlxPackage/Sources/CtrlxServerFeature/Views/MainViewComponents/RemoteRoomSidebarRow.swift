import CtrlxServerCore
import CtrlxCommon
import CtrlxNetworking
import SwiftUI

/// Sidebar row displaying a remote tmux session, grouped by session name
struct RemoteRoomSidebarRow: View, Equatable {
    @Environment(AppSettings.self) private var settings
    let data: RoomSidebarData
    var homeDirectory: String?
    var hostBadge: String?
    var activityTimeLabel: String?

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.data == rhs.data
            && lhs.homeDirectory == rhs.homeDirectory
            && lhs.hostBadge == rhs.hostBadge
            && lhs.activityTimeLabel == rhs.activityTimeLabel
    }

    var body: some View {
        rowContent
            .overlay(alignment: .leading) {
                RoomColorBar(color: data.customColor)
                    .padding(.leading, -16)
            }
            .overlay(alignment: .bottom) {
                if let sessionProgress = data.progress {
                    TerminalProgressBar(state: sessionProgress)
                        .padding(.bottom, -4)
                }
            }
    }

    private var rowContent: some View {
        HStack(alignment: .top, spacing: 8) {
            RoomStatusBadge(
                status: data.status,
                customEmoji: data.customEmoji
            )

            VStack(alignment: .leading, spacing: 2) {
                RoomFieldsView(
                    fields: data.agent != nil ? settings.sidebarFields : settings.sidebarTerminalFields,
                    customDescription: data.customDescription,
                    projectName: data.agent?.displayName,
                    sessionName: data.sessionName,
                    windowName: data.metadata.windowName,
                    terminalTitle: data.metadata.terminalTitle,
                    command: data.metadata.command,
                    currentPath: data.metadata.currentPath,
                    gitBranch: data.metadata.gitBranch,
                    latestEvent: nil,
                    homeDirectory: homeDirectory,
                    primaryTextColor: settings.theme.sidebarPrimaryTextColor,
                    secondaryTextColor: settings.theme.workspaceSecondaryTextColor
                )

                if hostBadge != nil || activityTimeLabel != nil {
                    HStack(spacing: 4) {
                        if let hostBadge {
                            Text(hostBadge)
                                .font(.caption2)
                                .foregroundStyle(settings.theme.workspaceSecondaryTextColor)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .background(.fill.tertiary, in: Capsule())
                                .lineLimit(1)
                        }
                        if let activityTimeLabel {
                            Text(activityTimeLabel)
                                .font(.caption2)
                                .foregroundStyle(settings.theme.workspaceSecondaryTextColor)
                                .lineLimit(1)
                        }
                    }
                }
            }

            Spacer(minLength: 4)

            if data.isPinned {
                Symbols.pinFill.image
                    .font(.caption2)
                    .foregroundStyle(.orange)
                    .accessibilityLabel("Pinned")
            }
        }
        // Expose session name to macOS accessibility tree so e2e tests can find sessions
        // regardless of which sidebar fields are configured.
        .accessibilityValue(data.sessionName)
        // Invisible text exposing session status and project name to macOS accessibility
        // tree for e2e tests. The Button that wraps this row can combine children into a
        // single label, dropping leaf Texts — these hidden labels give tests stable targets.
        .overlay {
            RoomAccessibilityOverlay(
                status: data.status?.label,
                projectName: data.agent?.displayName
            )
        }
        .padding(.vertical, 4)
        .contentShape(Rectangle())
    }
}
