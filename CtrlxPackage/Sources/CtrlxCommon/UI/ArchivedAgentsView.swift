import CtrlxNetworking
import SwiftUI

/// Compact modal sheet for "Archive with Note…" before closing an Agent tab.
public struct ArchiveWithNoteSheet: View {
    private let title: String
    private let onConfirm: (String?) -> Void
    private let onCancel: () -> Void

    @State private var noteText = ""
    @FocusState private var fieldFocused: Bool

    public init(
        title: String,
        onConfirm: @escaping (String?) -> Void,
        onCancel: @escaping () -> Void
    ) {
        self.title = title
        self.onConfirm = onConfirm
        self.onCancel = onCancel
    }

    private var trimmedNote: String {
        noteText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var remainingChars: Int {
        ArchivedAgentsWire.maxNoteChars - trimmedNote.count
    }

    private var isOverLimit: Bool {
        remainingChars < 0
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("Archive with Note")
                    .font(.headline)
                Spacer()
                Button("Cancel", action: onCancel)
                    .keyboardShortcut(.cancelAction)
                    .frame(minWidth: 44, minHeight: 44)
                    .accessibilityIdentifier("archive-with-note-cancel")
            }

            Text("Add an optional note for \"\(title)\" before closing and archiving it.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            TextEditor(text: $noteText)
                .font(.body)
                .focused($fieldFocused)
                .frame(minHeight: 88, maxHeight: 140)
                .padding(6)
                .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 8))
                .overlay(
                    RoundedRectangle(cornerRadius: 8)
                        .strokeBorder(isOverLimit ? Color.red : Color.secondary.opacity(0.25), lineWidth: 1)
                )
                .accessibilityIdentifier("archive-with-note-editor")

            HStack {
                Text(isOverLimit
                    ? "Note exceeds \(ArchivedAgentsWire.maxNoteChars) characters."
                    : "\(trimmedNote.count)/\(ArchivedAgentsWire.maxNoteChars)")
                    .font(.caption)
                    .foregroundStyle(isOverLimit ? .red : .secondary)
                    .monospacedDigit()
                Spacer()
                Button("Archive & Close") {
                    onConfirm(trimmedNote.isEmpty ? nil : trimmedNote)
                }
                .buttonStyle(.borderedProminent)
                .disabled(isOverLimit)
                .keyboardShortcut(.return, modifiers: .command)
                .frame(minWidth: 44, minHeight: 44)
                .accessibilityIdentifier("archive-with-note-confirm")
            }
        }
        .padding(16)
        #if os(macOS)
            .frame(minWidth: 380, idealWidth: 420)
        #endif
            .task {
                fieldFocused = true
            }
    }
}

/// Shared Mac & iOS view for browsing, searching, filtering, pinning, annotating,
/// resuming, forking, and deleting archived Agent tabs in a Room.
public struct ArchivedAgentsView: View {
    public enum FilterKind: Equatable, Hashable {
        case all
        case pinned
        case plugin(String)
    }

    private let access: ArchivedAgentsAccess
    private let title: String
    private let isHiddenRoomPreview: Bool
    private let highlightedEntryID: UUID?
    private let onLaunched: ((ArchivedAgentLaunchResult) -> Void)?
    private let close: () -> Void

    @State private var entries: [ArchivedAgentTabSummary] = []
    @State private var totalCount = 0
    @State private var hasMore = false
    @State private var loadedRevision: UUID?
    @State private var isLoading = false
    @State private var isLoadingMore = false
    @State private var inFlightLoadMoreTask: Task<Void, Never>?
    @State private var didScrollToHighlighted = false
    @State private var searchQuery = ""
    @State private var selectedFilter: FilterKind = .all
    @State private var errorMessage: String?
    @State private var editingNoteEntryID: UUID?
    @State private var noteDraft = ""
    @State private var isSavingNote = false
    @State private var pendingDeleteEntry: ArchivedAgentTabSummary?
    @State private var mutatingEntryIDs: Set<UUID> = []
    @State private var launchingAction: (entryID: UUID, isFork: Bool)?
    /// Preserves the request ID across retries of the same failed/ambiguous launch.
    @State private var pendingLaunchRequestIDs: [String: UUID] = [:]

    public init(
        access: ArchivedAgentsAccess,
        title: String,
        isHiddenRoomPreview: Bool = false,
        highlightedEntryID: UUID? = nil,
        onLaunched: ((ArchivedAgentLaunchResult) -> Void)? = nil,
        close: @escaping () -> Void
    ) {
        self.access = access
        self.title = title
        self.isHiddenRoomPreview = isHiddenRoomPreview
        self.highlightedEntryID = highlightedEntryID
        self.onLaunched = onLaunched
        self.close = close
    }

    private var availablePlugins: [String] {
        var seen: Set<String> = []
        var result: [String] = []
        for entry in entries where seen.insert(entry.pluginID).inserted {
            result.append(entry.pluginID)
        }
        return result.sorted()
    }

    private var trimmedSearchQuery: String {
        searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var needsFullScanForFilterOrSearch: Bool {
        !trimmedSearchQuery.isEmpty || selectedFilter != .all
    }

    private var paginationScanKey: String {
        "\(selectedFilter):\(trimmedSearchQuery):\(loadedRevision?.uuidString ?? "")"
    }

    private var filteredEntries: [ArchivedAgentTabSummary] {
        entries.filter { entry in
            switch selectedFilter {
            case .all:
                break
            case .pinned:
                guard entry.isPinned else { return false }
            case let .plugin(pluginID):
                guard entry.pluginID == pluginID else { return false }
            }
            guard !trimmedSearchQuery.isEmpty else { return true }
            return entry.matches(query: trimmedSearchQuery)
        }
    }

    private var currentRevision: UUID? {
        access.revision()
    }

    public var body: some View {
        VStack(spacing: 0) {
            headerBar
            Divider()
            if isHiddenRoomPreview {
                hiddenRoomBanner
                Divider()
            }
            if let errorMessage {
                errorBanner(errorMessage)
                Divider()
            }
            searchAndFilterBar
            Divider()
            contentArea
        }
        #if os(macOS)
        .background(Color(nsColor: .windowBackgroundColor))
        #endif
        .task {
            await loadInitial(preferCache: true)
        }
        .task(id: paginationScanKey) {
            guard needsFullScanForFilterOrSearch, hasMore else { return }
            await loadRemainingPages()
        }
        .onChange(of: currentRevision) { _, nextRevision in
            guard let nextRevision, nextRevision != loadedRevision else { return }
            Task { await loadInitial(preferCache: false) }
        }
        .onDisappear {
            inFlightLoadMoreTask?.cancel()
            inFlightLoadMoreTask = nil
        }
        .alert(
            "Delete Archived Agent?",
            isPresented: Binding(
                get: { pendingDeleteEntry != nil },
                set: {
                    if !$0 {
                        pendingDeleteEntry = nil
                    }
                }
            ),
            presenting: pendingDeleteEntry
        ) { entry in
            Button("Delete", role: .destructive) {
                Task { await deleteEntry(entry) }
            }
            Button("Cancel", role: .cancel) {
                pendingDeleteEntry = nil
            }
        } message: { entry in
            Text("Remove \"\(entry.title)\" from CtrlX's archive? Native CLI session files on disk will not be deleted.")
        }
    }

    // MARK: - Header & Banners

    private var headerBar: some View {
        HStack(spacing: 10) {
            HStack(spacing: 10) {
                Symbols.archivebox.image
                    .foregroundStyle(.secondary)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Archived Agents")
                        .font(.headline)
                        .lineLimit(1)
                    Text(totalCount > 0 ? "\(title) · \(totalCount)" : title)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 8)
            }
            .allowsHitTesting(false)
            Button {
                Task { await loadInitial(preferCache: false) }
            } label: {
                Label("Refresh", symbol: .arrowClockwise)
                    .labelStyle(.iconOnly)
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .disabled(isLoading || !access.isAvailable())
            .accessibilityIdentifier("archived-agents-refresh")

            Button(action: close) {
                Label("Close", symbol: .xmark)
                    .labelStyle(.iconOnly)
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .keyboardShortcut(.cancelAction)
            .accessibilityIdentifier("archived-agents-close")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        #if os(macOS)
            .background {
                FloatingPanelDragArea()
                    .help("Drag to move Archived Agents")
            }
        #endif
    }

    private var hiddenRoomBanner: some View {
        HStack(spacing: 8) {
            Symbols.infoCircle.image
                .foregroundStyle(.secondary)
            Text("This Room is currently hidden. Choose Resume or Fork on an archived Agent to restore it.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(.quaternary.opacity(0.35))
        .accessibilityIdentifier("archived-agents-hidden-room-banner")
    }

    private func errorBanner(_ message: String) -> some View {
        HStack(spacing: 8) {
            Symbols.exclamationmarkTriangle.image
                .foregroundStyle(.orange)
            Text(message)
                .font(.caption)
                .foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 4)
            Button {
                errorMessage = nil
            } label: {
                Label("Dismiss error", symbol: .xmarkCircleFill)
                    .labelStyle(.iconOnly)
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .accessibilityIdentifier("archived-agents-dismiss-error")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 6)
        .background(Color.orange.opacity(0.12))
        .accessibilityIdentifier("archived-agents-error-banner")
    }

    private var searchAndFilterBar: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Symbols.magnifyingglass.image
                    .foregroundStyle(.secondary)
                TextField("Search title, branch, note, or summary…", text: $searchQuery)
                    .textFieldStyle(.plain)
                    .accessibilityIdentifier("archived-agents-search")
                if !searchQuery.isEmpty {
                    Button {
                        searchQuery = ""
                    } label: {
                        Label("Clear search", symbol: .xmarkCircleFill)
                            .labelStyle(.iconOnly)
                            .frame(minWidth: 44, minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.borderless)
                    .accessibilityIdentifier("archived-agents-clear-search")
                }
            }
            .padding(.horizontal, 10)
            .frame(minHeight: 36)
            .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 8))

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    filterChip(title: "All", kind: .all, identifier: "archived-agents-filter-all")
                    filterChip(title: "Pinned", kind: .pinned, identifier: "archived-agents-filter-pinned")
                    ForEach(availablePlugins, id: \.self) { pluginID in
                        filterChip(
                            title: Self.displayName(for: pluginID),
                            kind: .plugin(pluginID),
                            identifier: "archived-agents-filter-\(pluginID)"
                        )
                    }
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    private func filterChip(title: String, kind: FilterKind, identifier: String) -> some View {
        let isSelected = selectedFilter == kind
        return Button {
            selectedFilter = kind
        } label: {
            Text(title)
                .font(.caption.weight(isSelected ? .semibold : .regular))
                .foregroundStyle(isSelected ? .white : .primary)
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .frame(minWidth: 44, minHeight: 32)
                .background(
                    isSelected ? Color.accentColor : Color.secondary.opacity(0.14),
                    in: Capsule()
                )
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .frame(minHeight: 44)
        .contentShape(Rectangle())
        .accessibilityIdentifier(identifier)
    }

    // MARK: - Content

    @ViewBuilder
    private var contentArea: some View {
        if !access.supportsArchivedAgents() {
            emptyState(
                title: "Host Update Required",
                message: "Update the Host Mac to use Archived Agent Tabs."
            )
        } else if isLoading, entries.isEmpty {
            VStack(spacing: 10) {
                ProgressView()
                Text("Loading archived Agents…")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding(24)
        } else if filteredEntries.isEmpty {
            if hasMore, isLoadingMore || isLoading {
                VStack(spacing: 10) {
                    ProgressView()
                    Text("Searching archived Agents…")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .padding(24)
            } else {
                VStack(spacing: 14) {
                    emptyState(
                        title: entries.isEmpty ? "No Archived Agents Yet" : "No Matching Archived Agents",
                        message: entries.isEmpty
                            ? "Closing an Agent tab with a conversation automatically archives it here for fast Resume or Fork."
                            : (hasMore
                                ? "No matches in the loaded items yet. Load more archived Agents to continue searching."
                                : "Try clearing the search query or switching the filter.")
                    )
                    if hasMore {
                        loadMoreButton
                            .padding(.horizontal, 14)
                            .padding(.bottom, 14)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        } else {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 10) {
                        ForEach(filteredEntries) { entry in
                            entryCard(entry)
                                .id(entry.id)
                        }
                        if hasMore {
                            loadMoreButton
                        }
                    }
                    .padding(14)
                }
                .onAppear {
                    scrollToHighlightedIfReady(using: proxy)
                }
                .onChange(of: filteredEntries.map(\.id)) { _, _ in
                    scrollToHighlightedIfReady(using: proxy)
                }
            }
        }
    }

    private var loadMoreButton: some View {
        Button {
            Task { await loadMore() }
        } label: {
            HStack(spacing: 8) {
                if isLoadingMore {
                    ProgressView()
                        .controlSize(.small)
                }
                Text(isLoadingMore ? "Loading…" : "Load More (\(entries.count) of \(totalCount))")
                    .font(.subheadline.weight(.medium))
            }
            .frame(maxWidth: .infinity, minHeight: 44)
            .background(Color.secondary.opacity(0.12), in: RoundedRectangle(cornerRadius: 10))
        }
        .buttonStyle(.plain)
        .disabled(isLoadingMore)
        .accessibilityIdentifier("archived-agents-load-more")
    }

    private func scrollToHighlightedIfReady(using proxy: ScrollViewProxy) {
        guard
            !didScrollToHighlighted,
            let highlightedEntryID,
            filteredEntries.contains(where: { $0.id == highlightedEntryID }) else {
            return
        }
        didScrollToHighlighted = true
        proxy.scrollTo(highlightedEntryID, anchor: .center)
    }

    private func emptyState(title: String, message: String) -> some View {
        VStack(spacing: 8) {
            Symbols.archivebox.image
                .font(.system(size: 28))
                .foregroundStyle(.secondary)
            Text(title)
                .font(.headline)
                .multilineTextAlignment(.center)
            Text(message)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(28)
        .accessibilityIdentifier("archived-agents-empty")
    }

    // MARK: - Card

    private func entryCard(_ entry: ArchivedAgentTabSummary) -> some View {
        let isHighlighted = highlightedEntryID == entry.id
        let isEditingNote = editingNoteEntryID == entry.id
        let isBusy = mutatingEntryIDs.contains(entry.id) || launchingAction?.entryID == entry.id
        let isResuming = launchingAction?.entryID == entry.id && launchingAction?.isFork == false
        let isForking = launchingAction?.entryID == entry.id && launchingAction?.isFork == true

        return VStack(alignment: .leading, spacing: 8) {
            // Title row
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                if entry.isPinned {
                    Symbols.pinFill.image
                        .font(.caption)
                        .foregroundStyle(.orange)
                        .accessibilityLabel("Pinned")
                }
                Text(entry.title)
                    .font(.headline)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 4)
                Text(entry.archivedAt, style: .relative)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            // Metadata row (wraps gracefully on narrow 375pt iOS screens and large Dynamic Type)
            metadataRow(entry)

            if let forkedFrom = entry.forkedFromTitle {
                HStack(spacing: 4) {
                    Symbols.arrowTriangleBranch.image
                        .font(.caption2)
                    Text("Forked from \(forkedFrom)")
                        .font(.caption)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .foregroundStyle(.secondary)
            }

            // Note preview or inline editor
            if isEditingNote {
                inlineNoteEditor(for: entry)
            } else if let note = entry.note, !note.isEmpty {
                HStack(alignment: .top, spacing: 6) {
                    Symbols.noteText.image
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(.top, 2)
                    Text(note)
                        .font(.subheadline)
                        .foregroundStyle(.primary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.accentColor.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
            }

            // Prompt / Reply previews
            if let prompt = entry.firstPromptPreview, !prompt.isEmpty {
                VStack(alignment: .leading, spacing: 2) {
                    Text("First prompt")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                    Text(prompt)
                        .font(.caption)
                        .foregroundStyle(.primary)
                        .lineLimit(3)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            if let reply = entry.lastReplyPreview, !reply.isEmpty {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Last reply")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                    Text(reply)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(4)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            // Action row (responsive layout preventing overlap on 375pt & large text)
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) {
                    primaryActionButtons(entry: entry, isBusy: isBusy, isResuming: isResuming, isForking: isForking)
                    Spacer(minLength: 4)
                    secondaryActionButtons(entry: entry, isBusy: isBusy)
                }
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 8) {
                        primaryActionButtons(entry: entry, isBusy: isBusy, isResuming: isResuming, isForking: isForking)
                    }
                    HStack(spacing: 8) {
                        secondaryActionButtons(entry: entry, isBusy: isBusy)
                    }
                }
            }
            .padding(.top, 2)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 10)
                .fill(isHighlighted ? Color.accentColor.opacity(0.10) : Color.secondary.opacity(0.08))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .strokeBorder(isHighlighted ? Color.accentColor : Color.secondary.opacity(0.18), lineWidth: isHighlighted ? 1.5 : 1)
                .allowsHitTesting(false)
        )
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("archived-agent-card-\(entry.id.uuidString)")
    }

    private func metadataRow(_ entry: ArchivedAgentTabSummary) -> some View {
        let pluginTitle: String = if let provider = entry.providerID, !provider.isEmpty {
            "\(Self.displayName(for: entry.pluginID)) · \(provider)"
        } else {
            Self.displayName(for: entry.pluginID)
        }
        return ViewThatFits(in: .horizontal) {
            HStack(spacing: 10) {
                pluginChip(pluginTitle)
                if let branch = entry.gitBranch, !branch.isEmpty {
                    branchChip(branch)
                }
                folderChip(entry.projectFolderName)
            }
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    pluginChip(pluginTitle)
                    if let branch = entry.gitBranch, !branch.isEmpty {
                        branchChip(branch)
                    }
                }
                folderChip(entry.projectFolderName)
            }
        }
        .font(.caption)
        .foregroundStyle(.secondary)
    }

    private func pluginChip(_ text: String) -> some View {
        Text(text)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(Color.secondary.opacity(0.14), in: Capsule())
            .fixedSize(horizontal: false, vertical: true)
    }

    private func branchChip(_ branch: String) -> some View {
        Label {
            Text(branch)
                .lineLimit(1)
        } icon: {
            Symbols.arrowTriangleBranch.image
        }
    }

    private func folderChip(_ folder: String) -> some View {
        Label {
            Text(folder)
                .lineLimit(1)
        } icon: {
            Symbols.folder.image
        }
    }

    @ViewBuilder
    private func primaryActionButtons(
        entry: ArchivedAgentTabSummary,
        isBusy: Bool,
        isResuming: Bool,
        isForking: Bool
    ) -> some View {
        Button {
            Task { await launch(entry: entry, isFork: false) }
        } label: {
            HStack(spacing: 5) {
                if isResuming {
                    ProgressView().controlSize(.small)
                } else {
                    Symbols.playFill.image
                }
                Text("Resume")
            }
            .padding(.horizontal, 12)
            .frame(minWidth: 44, minHeight: 38)
        }
        .buttonStyle(.borderedProminent)
        .frame(minHeight: 44)
        .disabled(isBusy || !entry.canResume || !access.isAvailable())
        .accessibilityIdentifier("archived-agent-resume-\(entry.id.uuidString)")

        Button {
            Task { await launch(entry: entry, isFork: true) }
        } label: {
            HStack(spacing: 5) {
                if isForking {
                    ProgressView().controlSize(.small)
                } else {
                    Symbols.arrowTriangleBranch.image
                }
                Text("Fork")
            }
            .padding(.horizontal, 12)
            .frame(minWidth: 44, minHeight: 38)
        }
        .buttonStyle(.bordered)
        .frame(minHeight: 44)
        .disabled(isBusy || !entry.canFork || !access.isAvailable())
        .accessibilityIdentifier("archived-agent-fork-\(entry.id.uuidString)")
    }

    @ViewBuilder
    private func secondaryActionButtons(entry: ArchivedAgentTabSummary, isBusy: Bool) -> some View {
        Button {
            Task { await togglePin(entry) }
        } label: {
            Label(entry.isPinned ? "Unpin" : "Pin", symbol: entry.isPinned ? .pinSlash : .pin)
                .labelStyle(.iconOnly)
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .disabled(isBusy || !access.isAvailable())
        .help(entry.isPinned ? "Unpin" : "Pin")
        .accessibilityIdentifier("archived-agent-pin-\(entry.id.uuidString)")

        Button {
            guard !isSavingNote else { return }
            editingNoteEntryID = entry.id
            noteDraft = entry.note ?? ""
            errorMessage = nil
        } label: {
            Label("Edit Note", symbol: .pencil)
                .labelStyle(.iconOnly)
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .disabled(isBusy || isSavingNote || !access.isAvailable())
        .help("Edit Note")
        .accessibilityIdentifier("archived-agent-edit-note-\(entry.id.uuidString)")

        Button(role: .destructive) {
            pendingDeleteEntry = entry
        } label: {
            Label("Delete", symbol: .trash)
                .labelStyle(.iconOnly)
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .disabled(isBusy || !access.isAvailable())
        .help("Delete")
        .accessibilityIdentifier("archived-agent-delete-\(entry.id.uuidString)")
    }

    private func inlineNoteEditor(for entry: ArchivedAgentTabSummary) -> some View {
        let trimmed = noteDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        let overLimit = trimmed.count > ArchivedAgentsWire.maxNoteChars
        return VStack(alignment: .leading, spacing: 6) {
            TextField("Add a note…", text: $noteDraft, axis: .vertical)
                .textFieldStyle(.roundedBorder)
                .lineLimit(2...5)
                .disabled(isSavingNote)
                .accessibilityIdentifier("archived-agent-note-field-\(entry.id.uuidString)")

            HStack {
                Text("\(trimmed.count)/\(ArchivedAgentsWire.maxNoteChars)")
                    .font(.caption2)
                    .foregroundStyle(overLimit ? .red : .secondary)
                    .monospacedDigit()
                Spacer()
                Button("Cancel") {
                    editingNoteEntryID = nil
                    noteDraft = ""
                }
                .frame(minWidth: 44, minHeight: 44)
                .disabled(isSavingNote)
                .accessibilityIdentifier("archived-agent-note-cancel-\(entry.id.uuidString)")

                Button(isSavingNote ? "Saving…" : "Save") {
                    Task { await saveNote(for: entry) }
                }
                .buttonStyle(.borderedProminent)
                .frame(minWidth: 44, minHeight: 44)
                .disabled(isSavingNote || overLimit || !access.isAvailable())
                .accessibilityIdentifier("archived-agent-note-save-\(entry.id.uuidString)")
            }
        }
        .padding(8)
        .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 8))
    }

    // MARK: - Data & Actions

    private func loadInitial(preferCache: Bool) async {
        guard access.supportsArchivedAgents() else { return }
        if !preferCache {
            inFlightLoadMoreTask?.cancel()
            inFlightLoadMoreTask = nil
        }
        if preferCache, let cached = access.cachedPage() {
            applyPage(cached, append: false)
            await loadUntilHighlightedEntryVisible()
            if needsFullScanForFilterOrSearch, hasMore {
                await loadRemainingPages()
            }
            return
        }
        isLoading = true
        defer { isLoading = false }
        do {
            let page = try await access.list(0, ArchivedAgentsWire.defaultPageLimit)
            applyPage(page, append: false)
            errorMessage = nil
        } catch is CancellationError {
            return
        } catch {
            errorMessage = error.localizedDescription
            return
        }
        await loadUntilHighlightedEntryVisible()
        if needsFullScanForFilterOrSearch, hasMore {
            await loadRemainingPages()
        }
    }

    private func loadUntilHighlightedEntryVisible() async {
        guard let targetID = highlightedEntryID else { return }
        while hasMore, !entries.contains(where: { $0.id == targetID }), !Task.isCancelled {
            let previousCount = entries.count
            let previousRevision = loadedRevision
            await loadMore()
            if (entries.count <= previousCount && loadedRevision == previousRevision) || errorMessage != nil {
                break
            }
        }
    }

    private func loadRemainingPages() async {
        while hasMore, !Task.isCancelled {
            let previousCount = entries.count
            let previousRevision = loadedRevision
            await loadMore()
            if (entries.count <= previousCount && loadedRevision == previousRevision) || errorMessage != nil {
                break
            }
        }
    }

    private func loadMore() async {
        // Coalesce concurrent pagination calls: an automatic search/highlight scan started while a
        // manual page fetch is in flight awaits that fetch instead of returning early and stopping.
        if let active = inFlightLoadMoreTask {
            await active.value
            return
        }
        guard hasMore else { return }
        let task = Task { @MainActor in
            isLoadingMore = true
            defer {
                isLoadingMore = false
                inFlightLoadMoreTask = nil
            }
            do {
                let page = try await access.list(entries.count, ArchivedAgentsWire.defaultPageLimit)
                if loadedRevision != nil, page.revision != loadedRevision {
                    // Revision advanced while paginating; reload cleanly from offset 0.
                    let fresh = try await access.list(0, ArchivedAgentsWire.defaultPageLimit)
                    applyPage(fresh, append: false)
                } else {
                    applyPage(page, append: true)
                }
                errorMessage = nil
            } catch is CancellationError {
                return
            } catch {
                errorMessage = error.localizedDescription
            }
        }
        inFlightLoadMoreTask = task
        await task.value
    }

    private func applyPage(_ page: ArchivedAgentsPage, append: Bool) {
        loadedRevision = page.revision
        totalCount = page.totalCount
        hasMore = page.hasMore
        if append {
            var existingIDs = Set(entries.map(\.id))
            for item in page.entries where existingIDs.insert(item.id).inserted {
                entries.append(item)
            }
        } else {
            entries = page.entries
        }
    }

    private func togglePin(_ entry: ArchivedAgentTabSummary) async {
        mutatingEntryIDs.insert(entry.id)
        defer { mutatingEntryIDs.remove(entry.id) }
        do {
            _ = try await access.setPinned(entry.id, !entry.isPinned)
            errorMessage = nil
            await loadInitial(preferCache: false)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func saveNote(for entry: ArchivedAgentTabSummary) async {
        guard !isSavingNote else { return }
        let targetID = entry.id
        let submittedDraft = noteDraft
        isSavingNote = true
        mutatingEntryIDs.insert(targetID)
        defer {
            isSavingNote = false
            mutatingEntryIDs.remove(targetID)
        }
        let trimmed = submittedDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            let updated = try await access.setNote(targetID, trimmed.isEmpty ? nil : trimmed)
            if let updated, let idx = entries.firstIndex(where: { $0.id == updated.id }) {
                entries[idx] = updated
            }
            if editingNoteEntryID == targetID, noteDraft == submittedDraft {
                editingNoteEntryID = nil
                noteDraft = ""
            }
            errorMessage = nil
        } catch {
            // Preserve editor & draft on failure so user can retry safely without losing text.
            errorMessage = error.localizedDescription
        }
    }

    private func deleteEntry(_ entry: ArchivedAgentTabSummary) async {
        pendingDeleteEntry = nil
        mutatingEntryIDs.insert(entry.id)
        defer { mutatingEntryIDs.remove(entry.id) }
        do {
            try await access.delete(entry.id)
            entries.removeAll { $0.id == entry.id }
            totalCount = max(0, totalCount - 1)
            if editingNoteEntryID == entry.id {
                editingNoteEntryID = nil
                noteDraft = ""
            }
            errorMessage = nil
        } catch {
            // Preserve entry on failure so the user sees accurate state.
            errorMessage = error.localizedDescription
        }
    }

    private func launch(entry: ArchivedAgentTabSummary, isFork: Bool) async {
        let actionKey = "\(entry.id.uuidString):\(isFork ? "fork" : "resume")"
        let requestID = pendingLaunchRequestIDs[actionKey] ?? UUID()
        pendingLaunchRequestIDs[actionKey] = requestID
        launchingAction = (entry.id, isFork)
        defer { launchingAction = nil }
        do {
            let result: ArchivedAgentLaunchResult = if isFork {
                try await access.fork(entry.id, requestID)
            } else {
                try await access.resume(entry.id, requestID)
            }
            pendingLaunchRequestIDs.removeValue(forKey: actionKey)
            errorMessage = nil
            onLaunched?(result)
            close()
        } catch let relayError as ViewerRelayClientError {
            switch relayError {
            case .timeout,
                 .notConnected,
                 .transportFailed:
                // Outcome on the Host is uncertain (reply may have been lost).
                // Keep `requestID` so retrying stays strictly idempotent.
                break
            case .commandFailed:
                pendingLaunchRequestIDs.removeValue(forKey: actionKey)
            }
            errorMessage = relayError.localizedDescription
        } catch {
            pendingLaunchRequestIDs.removeValue(forKey: actionKey)
            errorMessage = error.localizedDescription
        }
    }

    public static func displayName(for pluginID: String) -> String {
        switch pluginID {
        case "claude-code": "Claude Code"
        case "codex": "Codex"
        case "traex": "Traex"
        case "antigravity": "Antigravity"
        case "pi": "Pi"
        case "opencode": "OpenCode"
        default: pluginID
        }
    }
}
