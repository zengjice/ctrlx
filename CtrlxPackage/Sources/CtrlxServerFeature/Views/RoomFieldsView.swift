import CtrlxServerCore
import CtrlxCommon
import CtrlxNetworking
import SwiftUI

/// Renders sidebar session fields in the order configured by the user.
///
/// The first field with a non-empty value gets primary styling (`.body.weight(.medium)`).
/// Subsequent fields use caption styling. Fields whose value is nil or empty are skipped.
struct RoomFieldsView: View {
    let fields: [SidebarField]
    let customDescription: String?
    let projectName: String?
    let sessionName: String
    let windowName: String?
    let terminalTitle: String?
    let command: String?
    let currentPath: String?
    let gitBranch: String?
    let latestEvent: String?
    /// Remote host's home directory for proper path abbreviation (nil for local sessions)
    var homeDirectory: String?
    var primaryTextColor: Color = .primary
    var secondaryTextColor: Color = .secondary

    var body: some View {
        let visibleFields = fields.compactMap { field -> (SidebarField, String)? in
            guard let value = value(for: field), !value.isEmpty else { return nil }
            return (field, value)
        }

        VStack(alignment: .leading, spacing: 2) {
            if visibleFields.isEmpty {
                // Fallback: always show session name when no configured fields have values
                Text(sessionName)
                    .font(.body.weight(.medium))
                    .foregroundStyle(primaryTextColor)
                    .lineLimit(1)
            } else {
                ForEach(Array(visibleFields.enumerated()), id: \.element.0) { index, entry in
                    if index == 0 {
                        Text(entry.1)
                            .font(.body.weight(.medium))
                            .foregroundStyle(primaryTextColor)
                            .lineLimit(1)
                    } else {
                        Text(entry.1)
                            .font(entry.0 == .latestEvent ? .caption2 : .caption)
                            .foregroundStyle(entry.0 == .latestEvent ? AnyShapeStyle(.tertiary) : AnyShapeStyle(secondaryTextColor))
                            .lineLimit(entry.0 == .latestEvent ? 2 : 1)
                    }
                }
            }
        }
    }

    /// The first non-empty field value, used for alphabetical sorting
    var primaryLabel: String {
        RoomSortData.primaryLabel(
            fields: fields,
            customDescription: customDescription,
            projectName: projectName,
            sessionName: sessionName,
            windowName: windowName,
            terminalTitle: terminalTitle,
            command: command,
            currentPath: currentPath,
            gitBranch: gitBranch,
            homeDirectory: homeDirectory
        )
    }

    private func value(for field: SidebarField) -> String? {
        switch field {
        case .customDescription: customDescription
        case .projectName: projectName
        case .sessionName: sessionName
        case .windowName: windowName
        case .terminalTitle: terminalTitle
        case .command: command
        case .currentPath: currentPath?.abbreviatedPath(home: homeDirectory)
        case .gitBranch: gitBranch
        case .latestEvent: latestEvent
        // Rich field: drawn by the row as a telemetry meter, not a text value.
        case .tokenUsage: nil
        }
    }
}

// MARK: - Local Session Sort Data

/// The `LocalRoom` builders for `RoomSortData` (the shared core —
/// struct, priorities, remote builders — lives in CtrlxCommon so iOS can
/// sort with the same algorithm).
extension RoomSortData {
    /// Builds sort data for a local `LocalRoom` from the tracked pane
    /// states. Shared by the sidebar (`MainView`) and the menu bar dropdown so
    /// both surfaces order sessions identically — the menu's "same order as
    /// the sidebar" guarantee is this single builder plus the shared
    /// `SidebarSortMode.sorted`. Session-level state scans all windows while
    /// window- and pane-level fields come only from the active terminal.
    static func forLocalRoom(
        _ session: LocalRoom,
        paneStates: [String: PaneState],
        lastActivity: (String) -> Date?,
        sidebarFields: [SidebarField],
        sidebarTerminalFields: [SidebarField]
    ) -> RoomSortData {
        let claudeSession: AgentSession? = session.windows
            .flatMap(\.panes)
            .compactMap { paneStates[$0.paneId] }
            .representativeAgentPane?.agentSession

        // The displayed bucket the sidebar's status icon shows: the manual
        // "Set State" override (any pane, window/pane order) wins over the
        // agent state — the same scan the sidebar row itself performs.
        let stateOverride: CLIRoomState? = session.windows.lazy
            .flatMap(\.panes)
            .compactMap { paneStates[$0.paneId]?.cliSessionState }
            .first
        let displayed = CLIRoomState.displayed(override: stateOverride, agentState: claudeSession?.state)

        let metadata = session.activeWindowMetadata(paneStates: paneStates)
        let primaryPane = session.activeWindow?.activePane
        let paneState = primaryPane.flatMap { paneStates[$0.paneId] }

        let fields = claudeSession != nil ? sidebarFields : sidebarTerminalFields

        let label = primaryLabel(
            fields: fields,
            customDescription: paneState?.customDescription,
            projectName: claudeSession?.displayName,
            sessionName: session.sessionName,
            windowName: metadata.windowName,
            terminalTitle: metadata.terminalTitle,
            command: metadata.command,
            currentPath: metadata.currentPath,
            gitBranch: metadata.gitBranch
        )

        // Recency = the latest persisted task event or Host-side user interaction.
        // Not `.lazy`: max() consumes every element anyway, and a lazy chain
        // would escape the non-escaping `lastActivity` closure.
        let latestAgentActivity = session.windows
            .flatMap(\.panes)
            .compactMap { lastActivity($0.paneId) }
            .max()
        let latestActivity = [latestAgentActivity, session.lastUserInteractionAt(paneStates: paneStates)]
            .compactMap { $0 }
            .max()

        return RoomSortData(
            sessionName: session.sessionName,
            primaryLabel: label,
            hasClaude: claudeSession != nil,
            statusPriority: statusPriority(displayed: displayed),
            statusPriorityIdleFirst: statusPriorityIdleFirst(displayed: displayed),
            latestEventTimestamp: latestActivity,
            isPinned: session.isPinned(paneStates: paneStates)
        )
    }

    /// THE local session ordering: the sidebar and the menu bar dropdown both
    /// call this, so "same order as the sidebar" is enforced by the shared
    /// function rather than by convention at each call site.
    static func sortedLocalRooms(
        _ sessions: [LocalRoom],
        mode: SidebarSortMode,
        paneStates: [String: PaneState],
        lastActivity: (String) -> Date?,
        sidebarFields: [SidebarField],
        sidebarTerminalFields: [SidebarField],
        preferredSessionNames: [String] = []
    ) -> [LocalRoom] {
        let automaticOrder = mode.sorted(sessions) { session in
            forLocalRoom(
                session,
                paneStates: paneStates,
                lastActivity: lastActivity,
                sidebarFields: sidebarFields,
                sidebarTerminalFields: sidebarTerminalFields
            )
        }
        let ordered = RemoteRoomOrder.applying(preferredSessionNames, to: automaticOrder, sessionName: \.sessionName)
        return ordered.filter { !$0.isOrbie } + ordered.filter(\.isOrbie)
    }
}
