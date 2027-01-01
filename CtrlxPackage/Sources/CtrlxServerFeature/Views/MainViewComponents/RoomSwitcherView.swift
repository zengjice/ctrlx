import CtrlxCommon
import CtrlxNetworking
import CtrlxServerCore
import SwiftUI

struct RoomSwitcherItem: Identifiable, Equatable {
    let id: SidebarRoomSelection
    let name: String
    let title: String
    let host: String
    var isAvailable = true
    var status: RoomStatusPresentation?
    var isPinned = false
    var activityTimeLabel: String?
    var emoji: String?
    var color: String?

    var accessibilityID: String {
        switch id {
        case let .workspaceRoom(id): "session-switcher-result-room-\(id.uuidString)"
        case let .local(name): "session-switcher-result-local-\(name)"
        case let .remote(hostID, name): "session-switcher-result-remote-\(hostID)-\(name)"
        }
    }

    static func matching(_ items: [Self], query: String) -> [Self] {
        let words = query.split(whereSeparator: \.isWhitespace)
        return items.filter { item in
            words.allSatisfy { word in
                [item.name, item.title, item.host].contains { $0.localizedStandardContains(String(word)) }
            }
        }
    }
}

struct RoomSwitcherArchivedResult: Identifiable, Equatable, Sendable {
    let hostID: String?
    let hostName: String
    let summary: ArchivedAgentTabSummary
    let isHiddenRoom: Bool

    var id: String {
        "\(hostID ?? "local"):\(summary.id.uuidString)"
    }

    var accessibilityID: String {
        "session-switcher-archived-\(hostID ?? "local")-\(summary.id.uuidString)"
    }

    var snippet: String? {
        summary.note ?? summary.firstPromptPreview ?? summary.lastReplyPreview
    }
}

struct RoomSwitcherView: View {
    private enum SelectionTarget: Hashable {
        case room(SidebarRoomSelection)
        case archived(String)
    }

    let items: [RoomSwitcherItem]
    let current: SidebarRoomSelection?
    let onSelect: (SidebarRoomSelection) -> Void
    var searchArchived: (@MainActor (_ query: String) async -> [RoomSwitcherArchivedResult])?
    var onSelectArchived: ((RoomSwitcherArchivedResult) -> Void)?
    var archivedSearchDebounce: Duration = .milliseconds(150)

    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorSchemeContrast) private var contrast
    @State private var query = ""
    @State private var selection: SelectionTarget?
    @State private var hoveredTarget: SelectionTarget?
    @State private var archivedResults: [RoomSwitcherArchivedResult] = []
    @State private var archivedResultsQuery = ""
    @State private var isSearchingArchived = false
    @State private var searchGeneration = 0
    @FocusState private var searchFocused: Bool

    private var trimmedQuery: String {
        query.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var matches: [RoomSwitcherItem] {
        RoomSwitcherItem.matching(items, query: query)
    }

    private var visibleArchivedResults: [RoomSwitcherArchivedResult] {
        guard !trimmedQuery.isEmpty, archivedResultsQuery == trimmedQuery else { return [] }
        return archivedResults
    }

    private var selectableTargets: [SelectionTarget] {
        let rooms = matches.filter(\.isAvailable).map { SelectionTarget.room($0.id) }
        let archived = visibleArchivedResults.map { SelectionTarget.archived($0.id) }
        return rooms + archived
    }

    var body: some View {
        VStack(spacing: 12) {
            HStack {
                Text("Switch Room or Folder").font(.headline)
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            TextField(searchArchived == nil ? "Search rooms, folders, or hosts…" : "Search rooms, folders, hosts, or archived agents…", text: $query)
                .textFieldStyle(.roundedBorder)
                .focused($searchFocused)
                .accessibilityIdentifier("session-switcher-search")
                .onSubmit(openSelection)
                .onKeyPress(.downArrow) {
                    moveSelection(1)
                    return .handled
                }
                .onKeyPress(.upArrow) {
                    moveSelection(-1)
                    return .handled
                }
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        ForEach(matches) { item in
                            roomRow(item)
                        }

                        if !trimmedQuery.isEmpty, searchArchived != nil, isSearchingArchived || !visibleArchivedResults.isEmpty {
                            HStack(spacing: 6) {
                                Symbols.archivebox.image
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                Text("Archived Agents")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.secondary)
                                if isSearchingArchived {
                                    ProgressView()
                                        .controlSize(.mini)
                                }
                                Spacer()
                            }
                            .padding(.horizontal, 8)
                            .padding(.top, matches.isEmpty ? 2 : 10)
                            .padding(.bottom, 4)
                            .accessibilityIdentifier("session-switcher-archived-section")

                            ForEach(visibleArchivedResults) { result in
                                archivedRow(result)
                            }
                        }
                    }
                }
                .overlay {
                    if matches.isEmpty, visibleArchivedResults.isEmpty, !isSearchingArchived {
                        Text(trimmedQuery.isEmpty ? "No matching rooms or folders" : "No matching rooms, folders, or archived agents")
                            .foregroundStyle(.secondary)
                    }
                }
                .onChange(of: selection) { _, target in
                    if let target {
                        proxy.scrollTo(target)
                    }
                }
            }
            HStack {
                Text("↑ ↓ to choose · Esc to cancel")
                    .font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button(selectedArchivedResult != nil ? "Preview" : "Switch", action: openSelection)
                    .keyboardShortcut(.defaultAction)
                    .disabled(selection == nil || !selectableTargets.contains(selection!))
            }
        }
        .padding(16)
        .frame(width: 460, height: 380)
        .task {
            if let currentRoom = items.first(where: { $0.id == current && $0.isAvailable }) {
                selection = .room(currentRoom.id)
            } else if let first = matches.first(where: \.isAvailable) {
                selection = .room(first.id)
            }
            searchFocused = true
        }
        .task(id: trimmedQuery) {
            await performArchivedSearch(for: trimmedQuery)
        }
        .onChange(of: selectableTargets) { _, targets in
            if let selection, targets.contains(selection) {
                return
            }
            selection = targets.first
        }
    }

    private var selectedArchivedResult: RoomSwitcherArchivedResult? {
        guard case let .archived(id) = selection else { return nil }
        return visibleArchivedResults.first { $0.id == id }
    }

    private func roomRow(_ item: RoomSwitcherItem) -> some View {
        let target = SelectionTarget.room(item.id)
        let isSelected = selection == target
        let isHovered = hoveredTarget == target
        return Button { openRoom(item) } label: {
            HStack(spacing: 8) {
                Group {
                    if case let .workspaceRoom(roomID) = item.id {
                        WorkspaceRoomIconView(
                            roomID: roomID,
                            emoji: item.emoji,
                            color: item.color.flatMap(RoomColor.init(rawValue:)),
                            size: 16,
                            emojiFont: .caption
                        )
                    } else if let status = item.status {
                        RoomStatusIndicator(status: status)
                    } else {
                        Symbols.folder.image
                            .foregroundStyle(.secondary)
                    }
                }
                .frame(width: 16, height: 16)

                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 4) {
                        Text(item.title).lineLimit(1)
                        if item.isPinned {
                            Symbols.pinFill.image
                                .font(.caption2)
                                .foregroundStyle(.orange)
                        }
                    }
                    Text(switcherSubtitle(for: item))
                        .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer()
                if item.id == current {
                    Symbols.checkmark.image
                }
            }
            .padding(8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                isSelected
                    ? Color.accentColor.opacity(contrast == .increased ? 0.28 : 0.16)
                    : (isHovered ? Color.primary.opacity(0.06) : .clear),
                in: RoundedRectangle(cornerRadius: CtrlxCornerRadius.xs, style: .continuous)
            )
            .overlay {
                if isSelected, contrast == .increased {
                    RoundedRectangle(cornerRadius: CtrlxCornerRadius.xs, style: .continuous)
                        .strokeBorder(Color.accentColor, lineWidth: 1.25)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.ctrlxPressable(pressedScale: 0.99))
        .onHover { hovering in
            if hovering {
                hoveredTarget = target
                if item.isAvailable {
                    selection = target
                }
            } else if hoveredTarget == target {
                hoveredTarget = nil
            }
        }
        .disabled(!item.isAvailable)
        .id(target)
        .accessibilityIdentifier(item.accessibilityID)
    }

    private func archivedRow(_ result: RoomSwitcherArchivedResult) -> some View {
        let target = SelectionTarget.archived(result.id)
        return Button { openArchived(result) } label: {
            HStack(spacing: 8) {
                Symbols.archivebox.image
                    .foregroundStyle(.secondary)
                    .frame(width: 16, height: 16)

                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 4) {
                        Text(result.summary.title).lineLimit(1)
                        if result.summary.isPinned {
                            Symbols.pinFill.image
                                .font(.caption2)
                                .foregroundStyle(.orange)
                        }
                        if result.isHiddenRoom {
                            Text("Hidden folder")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .background(Color.secondary.opacity(0.14), in: Capsule())
                        }
                    }
                    Text(archivedSubtitle(for: result))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    if let snippet = result.snippet, !snippet.isEmpty {
                        Text(snippet)
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                            .lineLimit(1)
                    }
                }
                Spacer()
            }
            .padding(8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(selection == target ? Color.accentColor.opacity(0.15) : .clear, in: .rect(cornerRadius: 6))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .id(target)
        .accessibilityIdentifier(result.accessibilityID)
    }

    private func performArchivedSearch(for currentQuery: String) async {
        searchGeneration &+= 1
        let generation = searchGeneration
        guard !currentQuery.isEmpty, let searchArchived else {
            archivedResults = []
            archivedResultsQuery = ""
            isSearchingArchived = false
            return
        }
        if archivedResultsQuery != currentQuery {
            archivedResults = []
            archivedResultsQuery = ""
        }
        isSearchingArchived = true
        do {
            try await Task.sleep(for: archivedSearchDebounce)
        } catch {
            if generation == searchGeneration {
                isSearchingArchived = false
            }
            return
        }
        guard !Task.isCancelled, generation == searchGeneration else { return }
        let results = await searchArchived(currentQuery)
        guard !Task.isCancelled, generation == searchGeneration else { return }
        archivedResultsQuery = currentQuery
        archivedResults = results
        isSearchingArchived = false
    }

    private func moveSelection(_ direction: Int) {
        let available = selectableTargets
        guard !available.isEmpty else {
            selection = nil
            return
        }
        let index = selection.flatMap { available.firstIndex(of: $0) }
            ?? (direction > 0 ? -1 : available.count)
        selection = available[(index + direction + available.count) % available.count]
    }

    private func openSelection() {
        guard let selection else { return }
        switch selection {
        case let .room(roomID):
            guard let item = matches.first(where: { $0.id == roomID }) else { return }
            openRoom(item)
        case let .archived(archivedID):
            guard let result = visibleArchivedResults.first(where: { $0.id == archivedID }) else { return }
            openArchived(result)
        }
    }

    private func openRoom(_ item: RoomSwitcherItem) {
        guard item.isAvailable else { return }
        dismiss()
        onSelect(item.id)
    }

    private func openArchived(_ result: RoomSwitcherArchivedResult) {
        dismiss()
        onSelectArchived?(result)
    }

    private func switcherSubtitle(for item: RoomSwitcherItem) -> String {
        var parts = [item.host, item.name]
        if let time = item.activityTimeLabel, item.isAvailable {
            parts.append(time)
        }
        if !item.isAvailable {
            parts.append("Offline")
        }
        return parts.joined(separator: " · ")
    }

    private func archivedSubtitle(for result: RoomSwitcherArchivedResult) -> String {
        var parts = [result.hostName, result.summary.roomName, ArchivedAgentsView.displayName(for: result.summary.pluginID)]
        if let branch = result.summary.gitBranch, !branch.isEmpty {
            parts.append(branch)
        }
        return parts.joined(separator: " · ")
    }
}
