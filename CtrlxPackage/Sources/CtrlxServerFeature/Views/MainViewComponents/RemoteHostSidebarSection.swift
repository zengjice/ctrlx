#if os(macOS)
    import AppKit
    import CtrlxServerCore
#endif
import CtrlxCommon
import CtrlxNetworking
import SwiftUI

/// Sidebar section for a remote Mac host's sessions, grouped by tmux session
struct RemoteHostSidebarSection: View {
    let host: PairedHost
    let connection: ViewerConnection?
    let roomStore: RoomStore
    let creatingSelection: NewRoomCreatingState?
    @Binding var selectedRemoteRoom: RemoteRoomSelection?
    let isHostDragging: Bool
    let isHostDropTargeted: Bool
    var isExpanded = true
    var summary: CrossHostHostSummary = .init(host: .local)
    var onToggleExpanded: (() -> Void)?
    var onOpenOrbie: (() -> Void)?
    let onHeaderFrameChange: (CGRect?) -> Void
    let onHostDragChanged: (CGPoint) -> Void
    let onHostDragEnded: (CGPoint) -> Void
    let onSelect: (RemoteRoomSelection) -> Void
    let onDetachSession: (String, CGPoint?) -> Void
    let onCreate: (RoomLaunchRequest) -> Void
    let onRename: (String, String) -> Void
    let onSetDescription: (String, String?) -> Void
    let onSetColor: (String, RoomColor?) -> Void
    let onSetEmoji: (String, String?) -> Void
    let onSetState: (String, CLIRoomState?) -> Void
    var onSetPinned: (String, Bool) -> Void = { _, _ in }
    var onNewNote: ((RemoteRoom) -> Void)?
    var claimedAgentIDs: Set<AgentID> = []
    var promotedRoomIDs: Set<UUID> = []
    var onPromoteToRoom: ((RemoteRoom) -> Void)?
    let onToggleYolo: (String, Bool) -> Void
    let onCloseSession: (String) -> Void

    @Environment(AppSettings.self) private var settings

    /// Unassigned remote sessions grouped by tmux session (mirrors local session grouping),
    /// excluding any panes already claimed by unified `WorkspaceRoom`s.
    private var tmuxSessions: [RemoteRoom] {
        let hostUUID = roomStore.workspaceCatalogsByHost[host.id]?.scope.hostID
        return roomStore.roomsForSidebar(for: host.id).compactMap {
            $0.excludingClaimedPanes(
                hostID: hostUUID,
                claimedAgentIDs: claimedAgentIDs,
                promotedRoomIDs: promotedRoomIDs
            )
        }
    }

    private var hasContent: Bool {
        !tmuxSessions.isEmpty
    }

    private var sortedSessions: [RemoteRoom] {
        RoomSortData.sortedRemoteRooms(
            tmuxSessions,
            mode: settings.sidebarSortMode,
            sidebarFields: settings.sidebarFields,
            sidebarTerminalFields: settings.sidebarTerminalFields,
            homeDirectory: roomStore.homeDirectoryByHost[host.id],
            preferredSessionNames: settings.remoteSessionOrder(for: host.id)
        )
    }

    var body: some View {
        Section {
            hostHeader

            if let mismatch = connection?.versionMismatch {
                RemoteHostVersionMismatchRow(host: host, mismatch: mismatch) {
                    Task { await connection?.enableReconnectAndRetry() }
                }
            } else if isExpanded {
                if connection?.hostSubscriptionInactive == true {
                    HStack(alignment: .top, spacing: 8) {
                        Symbols.exclamationmarkTriangle.image
                            .font(.system(size: 16))
                            .foregroundStyle(.orange)
                            .frame(width: 20)
                            .accessibilityHidden(true)

                        Text("Host's subscription expired")
                            .font(.callout)
                            .foregroundStyle(.orange)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .padding(.vertical, 2)
                    .accessibilityElement(children: .combine)
                } else if let restriction = connection?.relayClient.relayAccessRestriction {
                    Label(restriction.message, symbol: .exclamationmarkTriangle)
                        .font(.caption)
                        .foregroundStyle(.orange)
                        .accessibilityIdentifier("relay-access-restriction")
                } else if hasContent {
                    WorktreeStatusButton(repositories: roomStore.worktreeRepositoriesByHost[host.id] ?? [])
                    // The remote host's cross-session usage rollup (issue #598),
                    // from its SessionStateMessage — same collapsible cell the
                    // local section and the iOS list show.
                    if let overview = roomStore.usageOverview(for: host.id), !overview.isEmpty {
                        UsageOverviewView(overview: overview)
                            .padding(.vertical, 2)
                            .accessibilityIdentifier("usage-overview-remote-\(host.id)")
                    }
                    RoomReorderableRows(
                        sessions: sortedSessions, sessionName: \.sessionName,
                        selection: { .remote(hostID: host.id, sessionName: $0.sessionName) },
                        roomID: { $0.resourceRoom?.id ?? $0.windows.first?.panes.first?.workspaceIdentity?.sessionID },
                        onMove: moveSession, rowBackground: sessionBackground,
                        isSelected: {
                            selectedRemoteRoom?.sessionName == $0.sessionName
                                && selectedRemoteRoom?.hostId == host.id
                        },
                        usesNativeHighlight: settings.highlightSelectedSidebarSession,
                        onDetach: connection?.isHostConnected == true ? { session, point in onDetachSession(session.sessionName, point) } : nil,
                        canReorder: { !$0.isOrbie }
                    ) { session in
                        remoteRoomButton(session)
                    }
                } else if connection?.isHostConnected == true {
                    Text("No active folders")
                        .foregroundStyle(.secondary)
                        .font(.caption)
                } else {
                    Text("Host offline")
                        .foregroundStyle(.secondary)
                        .font(.caption)
                }
            }
        }
    }

    private var hostHeader: some View {
        SectionHeader(
            title: host.displayName(showUsername: settings.hasDuplicateHostName(for: host)),
            symbol: .laptopcomputer,
            isNewRoomDisabled: connection?.isHostConnected != true,
            newRoomButtonIdentifier: "new-session-remote-\(host.id)",
            orbieButtonIdentifier: "host-orbie-\(host.id)",
            orbieButtonHelp: "Open Orbie on \(host.displayName)",
            onOpenOrbie: onOpenOrbie,
            hasManualRoomOrder: !settings.remoteSessionOrder(for: host.id).isEmpty,
            onRestoreAutomaticOrder: { settings.setRemoteSessionOrder([], for: host.id) },
            isExpanded: onToggleExpanded == nil ? nil : isExpanded,
            collapsedSummary: collapsedSummaryText,
            hasCollapsedAttention: summary.attentionCount > 0 || connection?.hostSubscriptionInactive == true || connection?.relayClient.relayAccessRestriction != nil,
            onToggleExpanded: onToggleExpanded,
            trailing: {
                HStack(spacing: 6) {
                    Circle()
                        .fill(hostStatusColor)
                        .frame(width: 8, height: 8)

                    Symbols.line3Horizontal.image
                        .foregroundStyle(isHostDragging ? Color.accentColor : .secondary)
                        .frame(width: 32, height: 28)
                        .background(
                            isHostDragging ? Color.accentColor.opacity(0.14) : .clear,
                            in: .rect(cornerRadius: 5)
                        )
                        .contentShape(Rectangle())
                        .highPriorityGesture(
                            DragGesture(minimumDistance: 2, coordinateSpace: .global)
                                .onChanged { value in
                                    onHostDragChanged(value.location)
                                }
                                .onEnded { value in
                                    onHostDragEnded(value.location)
                                }
                        )
                        .accessibilityLabel("Reorder \(host.displayName)")
                        .accessibilityHint("Drag onto another host")
                        .accessibilityAction(named: "Move Up") {
                            moveHost(by: -1)
                        }
                        .accessibilityAction(named: "Move Down") {
                            moveHost(by: 1)
                        }
                        .help("Drag to reorder remote hosts")
                        .animation(.easeOut(duration: 0.1), value: isHostDragging)
                }
            },
            popover: {
                NewRoomContent(
                    title: "Start in Folder on \(host.displayName)",
                    projects: roomStore.projects(for: host.id),
                    isLoadingProjects: !roomStore.hasReceivedState(for: host.id),
                    creatingSelection: creatingSelection,
                    onCreate: onCreate,
                    launchAgents: roomStore.launchAgents(for: host.id),
                    directorySource: .remote(
                        hostID: host.id,
                        connection: connection,
                        supportsBrowsing: roomStore.hostsSupportingDirectoryBrowsing.contains(host.id),
                        supportsCreation: roomStore.hostsSupportingDirectoryCreation.contains(host.id),
                        supportsWorktrees: roomStore.hostsSupportingSessionWorktrees.contains(host.id)
                    ),
                    pluginShortName: { roomStore.presentation(forPluginID: $0)?.shortName ?? $0 }
                )
            }
        )
        .onGeometryChange(for: CGRect.self) { proxy in
            proxy.frame(in: .global)
        } action: { frame in
            onHeaderFrameChange(frame)
        }
        .onDisappear {
            onHeaderFrameChange(nil)
        }
        .background(isHostDropTargeted ? Color.accentColor.opacity(0.15) : .clear)
        .clipShape(.rect(cornerRadius: 6))
        .listRowInsets(EdgeInsets(top: 0, leading: 8, bottom: 0, trailing: 0))
        .listRowBackground(Color.clear)
        .listRowSeparator(.hidden)
        .accessibilityAddTraits(.isHeader)
        .contextMenu {
            if let onOpenOrbie {
                Button { onOpenOrbie() } label: {
                    Label("Open Orbie on \(host.displayName)", symbol: .sparkles)
                }
                Divider()
            }
            Button("Restore Automatic Order") { settings.setRemoteSessionOrder([], for: host.id) }
                .disabled(settings.remoteSessionOrder(for: host.id).isEmpty)
        }
    }

    private func remoteRoomButton(_ session: RemoteRoom) -> some View {
        RemoteRoomSidebarButton(
            host: host,
            connection: connection,
            roomStore: roomStore,
            session: session,
            onSelect: onSelect,
            onDetachSession: onDetachSession,
            onRename: onRename,
            onSetDescription: onSetDescription,
            onSetColor: onSetColor,
            onSetEmoji: onSetEmoji,
            onSetState: onSetState,
            onSetPinned: onSetPinned,
            onNewNote: onNewNote.map { action in { action(session) } },
            onPromoteToRoom: onPromoteToRoom.map { action in { action(session) } },
            onToggleYolo: onToggleYolo,
            onCloseSession: onCloseSession
        )
        .id(SidebarRoomCycling.remoteScrollID(hostID: host.id, sessionName: session.sessionName))
    }

    private func moveSession(_ source: String, to target: RoomDropTarget) {
        settings.setRemoteSessionOrder(
            target.moving(sortedSessions.map(\.sessionName), source: source),
            for: host.id
        )
    }

    private func sessionBackground(_ session: RemoteRoom) -> Color? {
        guard
            settings.highlightSelectedSidebarSession,
            selectedRemoteRoom?.sessionName == session.sessionName,
            selectedRemoteRoom?.hostId == host.id else { return nil }
        return settings.theme.selectedSidebarRowBackgroundColor
    }

    private func moveHost(by offset: Int) {
        guard
            let sourceIndex = settings.pairedHosts.firstIndex(where: { $0.id == host.id }),
            settings.pairedHosts.indices.contains(sourceIndex + offset)
        else {
            return
        }
        settings.moveHostPairing(
            sourceID: host.id,
            targetID: settings.pairedHosts[sourceIndex + offset].id
        )
    }

    private var collapsedSummaryText: String {
        if connection?.hostSubscriptionInactive == true {
            return "Subscription expired"
        }
        if connection?.relayClient.relayAccessRestriction != nil {
            return "Restricted"
        }
        return summary.summaryText(
            isOnline: connection?.isHostConnected == true,
            isConnecting: connection?.state == .connecting
        )
    }

    private var hostStatusColor: Color {
        guard let connection else { return .gray }
        if connection.hostSubscriptionInactive {
            return .orange
        }
        if connection.versionMismatch != nil {
            return .orange
        }
        if connection.isHostConnected {
            return .green
        }
        if connection.isRelayConnected {
            return .yellow
        }
        return .red
    }
}

/// Shared interactive row button for remote rooms across Host sections and Active/Recent rows.
struct RemoteRoomSidebarButton: View {
    let host: PairedHost
    let connection: ViewerConnection?
    let roomStore: RoomStore
    let session: RemoteRoom
    var hostBadge: String?
    var activityTimeLabel: String?
    let onSelect: (RemoteRoomSelection) -> Void
    let onDetachSession: (String, CGPoint?) -> Void
    let onRename: (String, String) -> Void
    let onSetDescription: (String, String?) -> Void
    let onSetColor: (String, RoomColor?) -> Void
    let onSetEmoji: (String, String?) -> Void
    let onSetState: (String, CLIRoomState?) -> Void
    var onSetPinned: (String, Bool) -> Void = { _, _ in }
    var onNewNote: (() -> Void)?
    var onPromoteToRoom: (() -> Void)?
    let onToggleYolo: (String, Bool) -> Void
    let onCloseSession: (String) -> Void

    @State private var isRenameRequested = false

    var body: some View {
        let data = RoomSidebarData(session: session)
        let canCreateNote = onNewNote != nil
            && connection?.isHostConnected == true
            && connection?.relayClient.hostSupportsRoomNotes == true
            && (session.resourceRoom?.id ?? session.windows.lazy.flatMap(\.panes).compactMap { $0.workspaceIdentity?.sessionID }.first) != nil
        let newNoteAction: (() -> Void)? = canCreateNote ? onNewNote : nil

        SidebarRoomNewNoteContainer(
            roomName: session.sessionName,
            accessibilityID: "room-row-new-note-\(host.id)-\(session.sessionName)",
            onNewNote: newNoteAction
        ) {
            Button {
                #if os(macOS)
                    if NSApp.currentEvent?.clickCount == 2 {
                        isRenameRequested = true
                    } else {
                        selectRemoteRoom()
                    }
                #else
                    selectRemoteRoom()
                #endif
            } label: {
                RemoteRoomSidebarRow(
                    data: data,
                    homeDirectory: roomStore.homeDirectoryByHost[host.id],
                    hostBadge: hostBadge,
                    activityTimeLabel: activityTimeLabel
                ).equatable()
            }
            .buttonStyle(.plain)
            .accessibilityChildren {
                RoomProgressAccessibilityProxy(progress: data.progress)
            }
        }
        .modifier(RoomWorktreeStatusModifier(
            repositories: roomStore.worktreeRepositoriesByHost[host.id] ?? [],
            paths: Set(session.windows.flatMap(\.panes).compactMap(\.gitWorktreePath))
        ))
        .modifier(DescriptionEditingModifier(
            sessionName: session.sessionName,
            currentDescription: data.customDescription,
            currentEmoji: data.customEmoji,
            isDisabled: connection?.isHostConnected != true,
            renameRequest: $isRenameRequested,
            onRename: onRename,
            onSetDescription: onSetDescription,
            onSetEmoji: onSetEmoji,
            additionalMenu: {
                if let onPromoteToRoom {
                    Button(action: onPromoteToRoom) {
                        Label("Promote to Room", symbol: .rectangleStackBadgePlus)
                    }
                    .disabled(connection?.isHostConnected != true)
                }
                if let newNoteAction {
                    Button(action: newNoteAction) {
                        Label("New Note", symbol: .noteTextBadgePlus)
                    }
                }
                if roomStore.hostsSupportingSessionPinning.contains(host.id) {
                    Button {
                        onSetPinned(session.sessionName, !data.isPinned)
                    } label: {
                        Label(
                            data.isPinned ? "Unpin Folder" : "Pin Folder",
                            symbol: data.isPinned ? .pinSlash : .pin
                        )
                    }
                    .disabled(connection?.isHostConnected != true)
                }
                Button {
                    onDetachSession(session.sessionName, nil)
                } label: {
                    Label("Open in New Window", symbol: .macwindow)
                }
                .disabled(connection?.isHostConnected != true)
                Divider()
                ColorContextMenuButtons(
                    currentColor: data.customColor,
                    isDisabled: connection?.isHostConnected != true
                ) { newColor in
                    onSetColor(session.sessionName, newColor)
                }

                StateContextMenuButtons(
                    currentState: data.displayedState,
                    hasOverride: data.cliState != nil,
                    isDisabled: connection?.isHostConnected != true
                ) { newState in
                    onSetState(session.sessionName, newState)
                }

                Divider()

                if let agentPaneID = data.agentPaneID {
                    Toggle(isOn: Binding(
                        get: { roomStore.isYoloModeEnabled(paneId: agentPaneID, hostId: host.id) },
                        set: { onToggleYolo(agentPaneID, $0) }
                    )) {
                        Label("Yolo Mode", symbol: .bolt)
                    }
                    .disabled(connection?.isHostConnected != true)

                    Divider()
                }

                Button(role: .destructive) {
                    onCloseSession(session.sessionName)
                } label: {
                    Label("Close Folder", symbol: .folderBadgeMinus)
                }
                .disabled(connection?.isHostConnected != true)

                Divider()
            }
        ))
    }

    private func selectRemoteRoom() {
        onSelect(RemoteRoomSelection(
            hostId: host.id,
            hostName: host.displayName,
            sessionName: session.sessionName
        ))
    }
}

enum RemoteHostDropTarget {
    static func hostID(
        at location: CGPoint,
        orderedHostIDs: [String],
        headerFrames: [String: CGRect],
        excluding sourceID: String
    ) -> String? {
        guard headerFrames[sourceID]?.contains(location) != true else { return nil }

        var closest: (hostID: String, distance: CGFloat)?
        for hostID in orderedHostIDs where hostID != sourceID {
            guard let frame = headerFrames[hostID] else { continue }
            let horizontalTarget = frame.insetBy(dx: -8, dy: 0)
            guard horizontalTarget.minX...horizontalTarget.maxX ~= location.x else { continue }

            let distance = max(max(frame.minY - location.y, location.y - frame.maxY), 0)
            guard distance <= max(frame.height, 28) else { continue }
            if let current = closest {
                if distance < current.distance {
                    closest = (hostID, distance)
                }
            } else {
                closest = (hostID, distance)
            }
        }
        return closest?.hostID
    }
}
