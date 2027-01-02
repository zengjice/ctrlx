import CtrlxCommon
import CtrlxNetworking
import CtrlxServerCore
import CtrlxServerRuntime
import SwiftUI

/// Preferences tab for customizing which fields appear in sidebar session rows and their order.
struct SidebarLayoutSettingsView: View {
    @Environment(AppSettings.self) private var settings
    @Environment(AppCoordinator.self) private var coordinator

    @State private var selectedRoomType: RoomType = .claude

    enum RoomType: String, CaseIterable, Identifiable {
        case claude = "Agent Folders"
        case terminal = "Terminals"

        var id: String {
            rawValue
        }
    }

    var body: some View {
        @Bindable var settings = settings

        GeometryReader { geometry in
            ScrollView {
                VStack(spacing: 0) {
                    Picker("Folder Type", selection: $selectedRoomType) {
                        ForEach(RoomType.allCases) { type in
                            Text(type.rawValue).tag(type)
                        }
                    }
                    .pickerStyle(.segmented)
                    .padding(.horizontal)
                    .padding(.top)

                    HStack(alignment: .top, spacing: 16) {
                        FieldList(
                            title: "Available Fields",
                            height: max(120, min(280, geometry.size.height * 0.4)),
                            fields: .init(
                                get: { availableFields },
                                set: { _ in }
                            ),
                            isSource: false,
                            onAdd: { field in
                                switch selectedRoomType {
                                case .claude: settings.sidebarFields.append(field)
                                case .terminal: settings.sidebarTerminalFields.append(field)
                                }
                            }
                        )

                        FieldList(
                            title: "Visible Fields",
                            height: max(120, min(280, geometry.size.height * 0.4)),
                            fields: selectedRoomType == .claude
                                ? $settings.sidebarFields
                                : $settings.sidebarTerminalFields,
                            isSource: true
                        )
                    }
                    .padding()
                    .settingsAnchor(.sidebarFields)

                    Divider()

                    let layout = geometry.size.width < 600
                        ? AnyLayout(VStackLayout(alignment: .leading, spacing: 20))
                        : AnyLayout(HStackLayout(alignment: .top, spacing: 24))
                    layout {
                        SidebarPreview(
                            fields: activeFields,
                            isTerminal: selectedRoomType == .terminal
                        )

                        VStack(alignment: .leading, spacing: 16) {
                            VStack(alignment: .leading, spacing: 8) {
                                Text("Grouping")
                                    .font(.headline)

                                Picker(
                                    "Grouping",
                                    selection: Binding(
                                        get: { settings.effectiveSidebarGroupingMode },
                                        set: { settings.sidebarGroupingMode = $0 }
                                    )
                                ) {
                                    Text("Activity First").tag(RoomGroupingMode.activityFirst)
                                    Text("Grouped by Host").tag(RoomGroupingMode.byHost)
                                }
                                .pickerStyle(.radioGroup)
                                .labelsHidden()
                                Text("Activity First pins active and recent rooms and folders at the top of the sidebar.")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }

                            VStack(alignment: .leading, spacing: 8) {
                                Text("Recent Rooms")
                                    .font(.headline)

                                Picker("Recent Rooms", selection: $settings.recentRoomsRetention) {
                                    ForEach(RecentRoomsRetention.allCases) { retention in
                                        Text(retention.displayName).tag(retention)
                                    }
                                }
                                .pickerStyle(.menu)
                                .labelsHidden()
                                .accessibilityLabel("Recent Rooms Retention")
                                .accessibilityIdentifier("settings-recent-rooms-retention")
                                Text("How long inactive rooms stay in the Recent section in Activity First mode on this Mac. Choose Off to hide the section.")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            .settingsAnchor(.sidebarRecentRooms)

                            VStack(alignment: .leading, spacing: 8) {
                                Text("Sort Order")
                                    .font(.headline)

                                Picker("Sort Order", selection: $settings.sidebarSortMode) {
                                    ForEach(SidebarSortMode.allCases) { mode in
                                        Text(mode.displayName).tag(mode)
                                    }
                                }
                                .pickerStyle(.radioGroup)
                                .labelsHidden()
                                Text("Drag folders to use manual order. Use the sort button beside + to restore automatic sorting.")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            .settingsAnchor(.sidebarSort)
                        }
                    }
                    .padding()
                }
            }
        }
        .onChange(of: settings.sidebarSortMode) {
            // The sort mode rides SessionStateMessage so iOS viewers order
            // sessions like the host — push so a change lands immediately.
            Task {
                await coordinator.connectedViewerManager?.pushSessionStateToAll()
            }
        }
    }

    private var activeFields: [SidebarField] {
        switch selectedRoomType {
        case .claude: settings.sidebarFields
        case .terminal: settings.sidebarTerminalFields
        }
    }

    private var allFieldsForType: [SidebarField] {
        switch selectedRoomType {
        case .claude: SidebarField.allCases
        case .terminal: SidebarField.terminalFields
        }
    }

    private var availableFields: [SidebarField] {
        allFieldsForType.filter { !activeFields.contains($0) }
    }
}

// MARK: - Field List

private struct FieldList: View {
    let title: String
    let height: CGFloat
    @Binding var fields: [SidebarField]
    let isSource: Bool
    var onAdd: ((SidebarField) -> Void)?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(.headline)

            List {
                if isSource {
                    ForEach(fields) { field in
                        FieldRow(field: field, isSource: true) {
                            fields.removeAll { $0 == field }
                        }
                        .draggable(field.rawValue)
                    }
                    .onMove { source, destination in
                        fields.move(fromOffsets: source, toOffset: destination)
                    }
                } else {
                    ForEach(fields) { field in
                        FieldRow(field: field, isSource: false) {
                            onAdd?(field)
                        }
                    }
                }
            }
            .listStyle(.bordered)
            .frame(height: height)
            .dropDestination(for: String.self) { items, _ in
                guard isSource else { return false }
                for rawValue in items {
                    guard let field = SidebarField(rawValue: rawValue) else { continue }
                    if !fields.contains(field) {
                        fields.append(field)
                    }
                }
                return true
            }
        }
        .frame(maxWidth: .infinity)
    }
}

// MARK: - Field Row

private struct FieldRow: View {
    let field: SidebarField
    let isSource: Bool
    let action: () -> Void

    var body: some View {
        HStack {
            if isSource {
                Symbols.line3Horizontal.image
                    .foregroundStyle(.tertiary)
            }

            Text(field.displayName).lineLimit(1)

            Spacer()

            Button {
                action()
            } label: {
                (isSource ? Symbols.minusCircleFill : Symbols.plusCircleFill).image
                    .foregroundStyle(isSource ? .red : .green)
            }
            .buttonStyle(.borderless)
            .accessibilityLabel("\(isSource ? "Remove" : "Add") \(field.displayName)")
        }
        .contentShape(Rectangle())
    }
}

// MARK: - Preview

private struct SidebarPreview: View {
    let fields: [SidebarField]
    var isTerminal = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Preview")
                .font(.headline)

            HStack(alignment: .top, spacing: 8) {
                if isTerminal {
                    Symbols.terminal.image
                        .font(.system(size: 16))
                        .foregroundStyle(.secondary)
                        .frame(width: 20)
                        .padding(.top, 2)
                } else {
                    Circle()
                        .fill(.green)
                        .frame(width: 10, height: 10)
                        .padding(.top, 4)
                }

                VStack(alignment: .leading, spacing: 2) {
                    RoomFieldsView(
                        fields: fields,
                        customDescription: "My Feature Branch",
                        projectName: isTerminal ? nil : "CtrlX",
                        sessionName: "dev",
                        windowName: "terminal 1",
                        terminalTitle: isTerminal ? nil : "claude",
                        command: isTerminal ? "zsh" : "claude",
                        currentPath: "~/Development/CtrlX",
                        gitBranch: "feature/sidebar-git-branch",
                        latestEvent: isTerminal ? nil : "Reading file Package.swift"
                    )

                    // The Token Usage field renders a rich telemetry meter, not a
                    // text value — show a representative sample so the preview is
                    // honest about what enabling the field looks like.
                    if fields.contains(.tokenUsage) {
                        SessionTelemetrySummary(
                            telemetry: SessionTelemetry(tokensUsed: 12_400, costUSD: 0.42, model: "claude-opus-4-8"),
                            permissionMode: "acceptEdits"
                        )
                    }
                }
            }
            .padding(12)
            .background(.fill.quaternary, in: RoundedRectangle(cornerRadius: 8))
        }
    }
}

#Preview {
    SidebarLayoutSettingsView()
        .environment(AppSettings())
        .frame(width: 600, height: 500)
}
