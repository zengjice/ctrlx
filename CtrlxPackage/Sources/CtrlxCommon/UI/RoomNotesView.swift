#if os(macOS)
    import AppKit
#else
    import UIKit
#endif
import CtrlxNetworking
import Dependencies
import SwiftUI
import UniformTypeIdentifiers

@MainActor
public struct RoomNotesView: View {
    public enum PresentationAction: Sendable { case newNote, showList, toggleList }

    public enum PresentationOutcome: Sendable, Equatable {
        case show
        case hidden
        case failed
    }

    public static let confirmedMultilinePasteKey = "roomNotesConfirmedMultilinePaste"

    let access: RoomNotesAccess
    let title: String
    let autoEnterNewWhenEmpty: Bool
    let terminalSender: RoomNoteTerminalSender?
    let registerClose: (@escaping (Bool) async -> Bool) -> Void
    let registerPresentation: (@escaping @MainActor (PresentationAction) async -> PresentationOutcome) -> Void
    let close: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.calendar) private var calendar
    @Environment(\.timeZone) private var timeZone
    #if os(iOS)
        @Environment(\.verticalSizeClass) private var verticalSizeClass
    #endif
    @Dependency(RoomNoteClipboardClient.self) private var clipboard
    @Dependency(PreferencesService.self) private var preferences
    @Dependency(\.continuousClock) private var clock
    @Dependency(\.date.now) private var now
    @State private var notes: [RoomNoteSummary] = []
    @State private var snapshotRevision: UUID?
    @State private var refreshBaseRevision: UUID?
    @State private var acknowledgedWriteRevisions: [UUID] = []
    private struct RefreshID: Equatable {
        let revision: UUID?
        let busy: Bool
        let presented: Bool
    }

    private struct ContentRequest: Identifiable {
        enum Purpose {
            case open
            case copy
            case sendToTerminal(RoomNoteTerminalTarget)
        }

        let id = UUID()
        let note: RoomNoteSummary
        let purpose: Purpose
    }

    private struct ListFocusID: Equatable {
        let editing: Bool
        let showingDone: Bool
        let presented: Bool
        let hasNotes: Bool
        let requestingContent: Bool
    }

    private struct PendingTerminalSend: Identifiable {
        let id = UUID()
        let content: RoomNoteContent
        let target: RoomNoteTerminalTarget
    }

    private enum ActiveAlert: Identifiable {
        case delete(RoomNoteSummary)
        case multilinePaste(PendingTerminalSend)

        var id: String {
            switch self {
            case let .delete(note): "delete-\(note.id.uuidString)"
            case let .multilinePaste(pending): "multiline-\(pending.id.uuidString)"
            }
        }
    }

    @MainActor
    final private class ActiveMutation {
        var task: Task<Bool, Never>?
    }

    @State private var loading: Bool
    @State private var didLoad: Bool
    @State private var hasShownList: Bool
    @State private var didApplyInitialEmptyAutoNew: Bool
    @State private var contentRequest: ContentRequest?
    @State private var terminalSendRequest: PendingTerminalSend?
    @State private var activeAlert: ActiveAlert?
    @State private var loadError: String?
    @State private var busy = false
    @State private var activeMutation = ActiveMutation()
    @State private var originalContent: RoomNoteContent?
    @State private var originalReminderDate: RoomNoteDate?
    @State private var draftReminderDate: RoomNoteDate?
    @State private var pendingID = UUID()
    @State private var editing: Bool
    @State private var showingDone = false
    @State private var returnToActiveOnExit = false
    @State private var noteID: UUID?
    @State private var draft = RoomNoteContent()
    @State private var editorID = UUID()
    @State private var selectedIndex = 0
    @State private var scrollSelectionNonce = 0
    @State private var gridColumns = 2
    @State private var thumbnailCache = RoomNoteDecodedThumbnailCache()
    @State private var reminderClockDate: Date?
    @State private var presented = true
    @State private var error: String?
    @State private var copyError: String?
    @State private var copyFeedbackID: UUID?
    @State private var imageImport: RoomNoteImageImport?
    @State private var imagePickerEditorID: UUID?
    @State private var showingImageFiles = false
    @State private var showingPhotoLibrary = false
    @FocusState private var listFocused: Bool

    public init(
        access: RoomNotesAccess,
        title: String,
        newNote: Bool,
        autoEnterNewWhenEmpty: Bool = true,
        terminalSender: RoomNoteTerminalSender? = nil,
        registerClose: @escaping (@escaping (Bool) async -> Bool) -> Void = { _ in },
        registerPresentation: @escaping (@escaping @MainActor (PresentationAction) async -> PresentationOutcome) -> Void = { _ in },
        close: @escaping () -> Void
    ) {
        self.access = access
        self.title = title
        self.autoEnterNewWhenEmpty = autoEnterNewWhenEmpty
        self.terminalSender = terminalSender
        self.registerClose = registerClose
        self.registerPresentation = registerPresentation
        self.close = close
        if let cached = access.cachedCatalog(), let currentRevision = access.revision(), cached.revision == currentRevision {
            let shouldAutoNew = autoEnterNewWhenEmpty && !cached.notes.contains { !$0.isCompleted }
            let startEditing = newNote || shouldAutoNew
            _notes = State(initialValue: cached.notes)
            _snapshotRevision = State(initialValue: cached.revision)
            _refreshBaseRevision = State(initialValue: cached.revision)
            _didLoad = State(initialValue: true)
            _loading = State(initialValue: false)
            _editing = State(initialValue: startEditing)
            _hasShownList = State(initialValue: !startEditing)
            _didApplyInitialEmptyAutoNew = State(initialValue: true)
        } else {
            _didLoad = State(initialValue: false)
            _loading = State(initialValue: !newNote)
            _editing = State(initialValue: newNote)
            _hasShownList = State(initialValue: false)
            _didApplyInitialEmptyAutoNew = State(initialValue: newNote || !autoEnterNewWhenEmpty)
        }
    }

    private var hasContent: Bool {
        !draft.isEmpty
    }

    private var activeCount: Int {
        notes.count { !$0.isCompleted }
    }

    private var doneCount: Int {
        notes.count(where: \.isCompleted)
    }

    private var hasActiveReminder: Bool {
        notes.contains { !$0.isCompleted && $0.reminderDate != nil }
    }

    private var visibleNotes: [RoomNoteSummary] {
        notes.filter { $0.isCompleted == showingDone }
    }

    private var noteColor: Color {
        if draftReminderDate?.isDue(at: now) == true, notes.first(where: { $0.id == noteID })?.isCompleted != true {
            return .red
        }
        if notes.first(where: { $0.id == noteID })?.status == .pendingAcceptance {
            return .gray
        }
        return AgentNotePalette.color(at: noteID.flatMap { id in notes.firstIndex { $0.id == id } } ?? 0)
    }

    private func nextStatus(for note: RoomNoteSummary?) -> RoomNoteStatus {
        let status = note?.status ?? .active
        return access.supportsStatus() ? status.next : status == .done ? .active : .done
    }

    private func previousStatus(for note: RoomNoteSummary?) -> RoomNoteStatus? {
        guard access.supportsStatus(), let note else { return nil }
        return note.status.previous
    }

    private var canChangeStatus: Bool {
        access.supportsStatus() || access.supportsCompletion()
    }

    private var importingImages: Bool {
        imageImport != nil
    }

    private var choosingImages: Bool {
        showingImageFiles || showingPhotoLibrary
    }

    private var sendingToTerminal: Bool {
        terminalSendRequest != nil
    }

    private var canSendCurrentDraftToTerminal: Bool {
        guard let terminalSender, hasContent, !busy, !sendingToTerminal, !importingImages, !choosingImages, terminalSender.isAvailable else { return false }
        return draft.images.isEmpty || terminalSender.canSendImages()
    }

    public var body: some View {
        VStack(spacing: 0) {
            headerBar
            ZStack {
                if didLoad, !loading, !editing || hasShownList {
                    VStack(spacing: 0) {
                        filterBar
                        if !editing, let issue = error ?? copyError ?? loadError {
                            errorBanner(issue)
                        }
                        cardsList.disabled(contentRequest != nil)
                    }
                    .disabled(editing)
                    .opacity(editing ? 0 : 1)
                    .allowsHitTesting(!editing)
                    .accessibilityHidden(editing)
                    .onAppear {
                        hasShownList = true
                    }
                }
                if editing {
                    VStack(spacing: 0) {
                        if let issue = error ?? copyError ?? loadError {
                            errorBanner(issue)
                        }
                        editor
                    }
                } else if loading {
                    VStack(spacing: 0) {
                        if let issue = error ?? copyError ?? loadError {
                            errorBanner(issue)
                        }
                        ProgressView("Loading notes…").frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                } else if !didLoad {
                    VStack(spacing: 0) {
                        if let issue = error ?? copyError ?? loadError {
                            errorBanner(issue)
                        }
                        ContentUnavailableView("Notes unavailable", symbol: .exclamationmarkTriangle, description: "Connect to an updated Host to load these notes.")
                    }
                }
            }
        }
        .background {
            #if os(macOS)
                Color(nsColor: .windowBackgroundColor)
                    .overlay {
                        if editing {
                            noteColor.opacity(0.08)
                        }
                    }
            #else
                Color(.systemBackground)
                    .overlay {
                        if editing {
                            noteColor.opacity(0.06)
                        }
                    }
                    .ignoresSafeArea()
            #endif
        }
        .overlay {
            if let request = contentRequest {
                VStack(spacing: 12) {
                    ProgressView(contentProgressTitle(for: request.purpose))
                    Button { contentRequest = nil } label: {
                        Text("Cancel")
                            .frame(minWidth: headerButtonSize, minHeight: headerButtonSize)
                            .contentShape(Rectangle())
                    }
                }
                .padding(24).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
            } else if sendingToTerminal {
                ProgressView("Sending to terminal…")
                    .padding(24).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
            }
        }
        .alert(item: $activeAlert) { alert in
            switch alert {
            case let .delete(note):
                Alert(
                    title: Text("Delete Note?"),
                    message: Text("This permanently deletes the note and its images on all devices."),
                    primaryButton: .destructive(Text("Delete")) {
                        Task { await deleteNote(note) }
                    },
                    secondaryButton: .cancel()
                )
            case let .multilinePaste(pending):
                Alert(
                    title: Text("Paste Multi-Line Note?"),
                    message: Text("This note contains line breaks. Pasting it into a terminal may run commands immediately. CtrlX pastes the note as-is without adding Enter."),
                    primaryButton: .default(Text("Paste to Terminal")) {
                        preferences.setBool(true, Self.confirmedMultilinePasteKey)
                        terminalSendRequest = pending
                    },
                    secondaryButton: .cancel()
                )
            }
        }
        .sheet(isPresented: $showingPhotoLibrary) {
            PhotoLibraryPicker(limit: AgentWorkflowWire.maximumAttachments) { photos in
                receiveImages(photos.map(AgentWorkflowImageSource.libraryPhoto))
            }
        }
        .fileImporter(isPresented: $showingImageFiles, allowedContentTypes: [.image], allowsMultipleSelection: true) { result in
            switch result {
            case let .success(urls): receiveImages(urls.map(AgentWorkflowImageSource.file))
            case let .failure(failure):
                if (failure as? CocoaError)?.code != .userCancelled {
                    error = failure.localizedDescription
                }
            }
        }
        .disabled(busy || sendingToTerminal)
        #if os(macOS)
            .interactiveDismissDisabled(editing && hasContent || busy || sendingToTerminal || importingImages || choosingImages)
            .onExitCommand { Task { _ = await finish(animated: true) } }
            .background {
                if editing {
                    Button("Save Note") { Task { await saveInPlace() } }
                        .keyboardShortcut("s", modifiers: .command)
                        .hidden().accessibilityHidden(true)
                } else {
                    Button("Open Note") {
                        guard !visibleNotes.isEmpty, activeAlert == nil, contentRequest == nil else { return }
                        open(visibleNotes[min(selectedIndex, visibleNotes.count - 1)])
                    }
                    .keyboardShortcut(.return, modifiers: [])
                    .disabled(visibleNotes.isEmpty || activeAlert != nil)
                    .hidden().accessibilityHidden(true)
                    Button("Copy Note", action: copySelectedNote)
                        .keyboardShortcut("c", modifiers: .command)
                        .disabled(visibleNotes.isEmpty || contentRequest != nil || activeAlert != nil)
                        .hidden().accessibilityHidden(true)
                    Button("Hide Notes") { Task { _ = await finish(animated: true) } }
                        .noteKeyboardShortcut(.showAgentNotes)
                        .hidden().accessibilityHidden(true)
                }
            }
        #else
            .background {
                RoomNotesSheetDismissal(saveBeforeDismiss: editing && hasContent || busy || sendingToTerminal || importingImages || choosingImages) {
                    Task { _ = await finish(animated: false) }
                }
                .frame(width: 0, height: 0)
            }
        #endif
            .onAppear {
                registerClose { animated in await finish(animated: animated) }
                registerPresentation { action in
                    if case .toggleList = action, !editing {
                        return await finish(animated: true) ? .hidden : .failed
                    }
                    let reopening = !presented
                    presented = true
                    switch action {
                    case .newNote:
                        return await beginNew() ? .show : .failed
                    case .showList,
                         .toggleList:
                        if reopening {
                            let revisionMatches = matchesCurrentRevision(access.revision())
                            if didLoad, revisionMatches {
                                if notes.isEmpty || (!showingDone && activeCount == 0) {
                                    return await beginNew() ? .show : .failed
                                }
                            } else {
                                didApplyInitialEmptyAutoNew = false
                                return await showList(suppressEmptyAutoNew: false) ? .show : .failed
                            }
                        }
                        return await showList() ? .show : .failed
                    }
                }
            }
            .task(id: RefreshID(revision: access.revision(), busy: busy || sendingToTerminal, presented: presented)) {
                guard !busy, !sendingToTerminal, presented else { return }
                await reload()
            }
            .task(id: contentRequest?.id) {
                guard let request = contentRequest else { return }
                do {
                    let note = try await access.content(request.note)
                    try Task.checkCancellation()
                    guard contentRequest?.id == request.id, presented else { return }
                    contentRequest = nil
                    switch request.purpose {
                    case .open:
                        openContent(note)
                    case .copy:
                        copy(note.content)
                        if !editing, presented {
                            listFocused = true
                        }
                    case let .sendToTerminal(target):
                        prepareAndSendToTerminal(content: note.content, target: target)
                    }
                } catch {
                    guard !Task.isCancelled, contentRequest?.id == request.id else { return }
                    self.error = error.localizedDescription
                    contentRequest = nil
                }
            }
            .task(id: terminalSendRequest?.id) {
                guard let request = terminalSendRequest else { return }
                defer {
                    if terminalSendRequest?.id == request.id {
                        terminalSendRequest = nil
                    }
                }
                await executeLockedTerminalSend(content: request.content, target: request.target)
            }
            .task(id: imageImport?.id) {
                guard let request = imageImport else { return }
                let originalDraft = draft
                defer {
                    if imageImport?.id == request.id {
                        imageImport = nil
                    }
                }
                do {
                    let content = try await request.adding(to: originalDraft)
                    try Task.checkCancellation()
                    guard imageImport?.id == request.id, request.editorID == editorID, editing, presented else { return }
                    guard access.supportsImages() else { throw RoomNotesWire.Failure("Update the Host Mac to use images in notes.") }
                    guard draft == originalDraft else { throw RoomNotesWire.Failure("The note changed while adding images. Its draft has been kept; select the images again.") }
                    draft = content
                    error = nil
                } catch is CancellationError {
                } catch {
                    guard imageImport?.id == request.id, request.editorID == editorID else { return }
                    self.error = error.localizedDescription
                }
            }
            .task(id: copyFeedbackID) {
                guard let receipt = copyFeedbackID else { return }
                do { try await clock.sleep(for: .seconds(2)) }
                catch { return }
                guard copyFeedbackID == receipt else { return }
                copyFeedbackID = nil
            }
            .onChange(of: editorID) {
                copyFeedbackID = nil
                copyError = nil
            }
            .onChange(of: editing) {
                copyFeedbackID = nil
                copyError = nil
            }
            .onChange(of: visibleNotes.count) { _, count in
                selectedIndex = min(selectedIndex, max(0, count - 1))
            }
    }

    // MARK: - Header & Filter

    private var headerBar: some View {
        let note = editing ? notes.first(where: { $0.id == noteID }) : nil
        return HStack(spacing: 8) {
            if editing {
                Button { Task { await showList() } } label: {
                    HStack(spacing: 4) {
                        Symbols.chevronLeft.image
                        Text(activeCount == 0 && doneCount > 0 && noteID == nil && !hasContent ? "Done · \(doneCount)" : "Notes")
                            .font(.subheadline.weight(.medium))
                            .lineLimit(1)
                    }
                    .fixedSize(horizontal: true, vertical: false)
                    .frame(minWidth: headerButtonSize, minHeight: headerButtonSize)
                    .contentShape(Rectangle())
                }
                .help("Show Notes").accessibilityLabel("Show Notes")
                .accessibilityIdentifier("agent-note-back")
                .noteKeyboardShortcut(.showAgentNotes)
                .disabled(importingImages || choosingImages)
            }
            HStack(spacing: 8) {
                Symbols.noteText.image.foregroundStyle(editing ? noteColor : .secondary)
                if isCompactVerticalEditing {
                    Text(noteID == nil ? "New Note" : "Note")
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                    Text("·").foregroundStyle(.tertiary)
                    Text(title).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.tail)
                } else {
                    VStack(alignment: .leading, spacing: 1) {
                        Text(editing ? (noteID == nil ? "New Note" : "Note") : (showingDone ? "Done Notes" : "Notes"))
                            .font(.headline)
                            .lineLimit(1)
                        Text(title).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
                Spacer(minLength: 4)
            }
            .layoutPriority(-1)
            .allowsHitTesting(false)
            #if os(iOS)
                if isCompactVerticalEditing {
                    if note?.isCompleted != true {
                        editorPinButton(note: note)
                    }
                    RoomNoteReminderControl(
                        date: $draftReminderDate,
                        supported: access.supportsDates(),
                        now: { now },
                        controlHeight: headerButtonSize,
                        compactStyle: true
                    )
                    .disabled(importingImages || choosingImages)
                    .fixedSize(horizontal: true, vertical: false)
                    .layoutPriority(1)
                }
            #endif
            if canDiscardUnsavedDraft {
                Button("Discard", role: .destructive) {
                    discardUnsavedDraft()
                }
                .font(.subheadline)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .frame(minWidth: headerButtonSize, minHeight: headerButtonSize)
                .contentShape(Rectangle())
                .help(noteID == nil ? "Discard unsaved note" : "Discard unsaved changes")
                .accessibilityIdentifier("agent-note-editor-discard")
                .disabled(importingImages || choosingImages)
            }
            Button { Task { await beginNew() } } label: {
                Symbols.plus.image
                    .frame(minWidth: headerButtonSize, minHeight: headerButtonSize)
                    .contentShape(Rectangle())
            }
            .help("New Note").accessibilityLabel("New Note")
            .accessibilityIdentifier("agent-note-header-new")
            .noteKeyboardShortcut(.newAgentNote)
            .disabled(importingImages || choosingImages)
            Button { Task { _ = await finish(animated: true) } } label: {
                Symbols.xmark.image
                    .frame(minWidth: headerButtonSize, minHeight: headerButtonSize)
                    .contentShape(Rectangle())
            }
            .help("Save and close (Esc)").accessibilityLabel("Close Notes")
            .accessibilityIdentifier("agent-note-close")
            .noteKeyboardShortcut(.closeTab)
            .disabled(importingImages || choosingImages)
        }
        .buttonStyle(.borderless)
        .padding(.horizontal, 16)
        .padding(.vertical, isCompactVerticalEditing ? 4 : 12)
        #if os(macOS)
            .background {
                FloatingPanelDragArea()
                    .help("Drag to move Notes")
            }
        #endif
    }

    private var isCompactVerticalEditing: Bool {
        #if os(iOS)
            editing && verticalSizeClass == .compact
        #else
            false
        #endif
    }

    private var headerButtonSize: CGFloat {
        #if os(iOS)
            isCompactVerticalEditing ? 36 : 44
        #else
            28
        #endif
    }

    private var filterBar: some View {
        HStack(spacing: 8) {
            filterPill(
                title: "Active",
                count: activeCount,
                symbol: .noteText,
                selected: !showingDone,
                accessibilityLabel: "Active Notes",
                accessibilityValue: "\(activeCount) active notes",
                identifier: "agent-notes-active-list"
            ) {
                changeFilter(showingDone: false)
            }
            filterPill(
                title: "Done",
                count: doneCount,
                symbol: showingDone ? .checkmarkCircleFill : .checkmarkCircle,
                selected: showingDone,
                accessibilityLabel: "Done Notes",
                accessibilityValue: "\(doneCount) done notes",
                identifier: "agent-notes-done-list"
            ) {
                changeFilter(showingDone: !showingDone)
            }
            Spacer()
        }
        .padding(.horizontal, 16)
        .padding(.bottom, 10)
    }

    private func filterPill(
        title: String,
        count: Int,
        symbol: Symbols,
        selected: Bool,
        accessibilityLabel: String,
        accessibilityValue: String,
        identifier: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 5) {
                symbol.image.font(.caption.weight(.semibold))
                Text("\(title) · \(count)")
                    .font(.caption.weight(selected ? .semibold : .medium).monospacedDigit())
            }
            .padding(.horizontal, 12)
            .frame(minWidth: headerButtonSize, minHeight: headerButtonSize == 44 ? 44 : 30)
            .foregroundStyle(selected ? .primary : .secondary)
            .background(selected ? Color.primary.opacity(0.1) : Color.primary.opacity(0.04), in: Capsule())
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(accessibilityLabel)
        .accessibilityValue(accessibilityValue)
        .accessibilityIdentifier(identifier)
    }

    @ViewBuilder
    private func errorBanner(_ issue: String) -> some View {
        if isCompactVerticalEditing {
            HStack(spacing: 8) {
                Text(issue).font(.caption).foregroundStyle(.red).lineLimit(1).textSelection(.enabled)
                Spacer(minLength: 4)
                Button { Task { await reload(force: true) } } label: {
                    Text("Refresh Notes").font(.caption)
                        .frame(minHeight: 28)
                        .contentShape(Rectangle())
                }
                if editing, hasContent, error != nil {
                    Button {
                        noteID = nil
                        originalContent = nil
                        originalReminderDate = nil
                        pendingID = UUID()
                        Task { _ = await finish(animated: true) }
                    } label: {
                        Text("Save as New Note").font(.caption)
                            .frame(minHeight: 28)
                            .contentShape(Rectangle())
                    }
                }
            }
            .padding(.horizontal, 16).padding(.bottom, 4)
        } else {
            VStack(spacing: 8) {
                Text(issue).font(.callout).foregroundStyle(.red).textSelection(.enabled)
                HStack(spacing: 12) {
                    Button { Task { await reload(force: true) } } label: {
                        Text("Refresh Notes")
                            .frame(minWidth: headerButtonSize, minHeight: headerButtonSize)
                            .contentShape(Rectangle())
                    }
                    if editing, hasContent, error != nil {
                        Button {
                            noteID = nil
                            originalContent = nil
                            originalReminderDate = nil
                            pendingID = UUID()
                            Task { _ = await finish(animated: true) }
                        } label: {
                            Text("Save as New Note")
                                .frame(minWidth: headerButtonSize, minHeight: headerButtonSize)
                                .contentShape(Rectangle())
                        }
                    }
                }
            }
            .padding(.horizontal, 16).padding(.bottom, 10)
        }
    }

    private func contentProgressTitle(for purpose: ContentRequest.Purpose) -> String {
        switch purpose {
        case .open: "Opening note…"
        case .copy: "Copying note…"
        case .sendToTerminal: "Sending to terminal…"
        }
    }

    // MARK: - Editor

    private var editor: some View {
        let note = notes.first(where: { $0.id == noteID })
        let compact = isCompactVerticalEditing
        return VStack(spacing: compact ? 6 : 12) {
            VStack(alignment: .leading, spacing: compact ? 0 : 6) {
                if !compact {
                    HStack(spacing: 8) {
                        RoundedRectangle(cornerRadius: 2).fill(noteColor.opacity(0.65))
                            .frame(width: 32, height: 4)
                        Spacer()
                        if note?.isCompleted != true {
                            editorPinButton(note: note)
                        }
                    }
                    .padding(.leading, 14)
                    .padding(.trailing, 6)
                    .padding(.top, 6)
                }
                AgentNoteTextEditor(
                    content: $draft,
                    selectAll: noteID != nil,
                    supportsImages: access.supportsImages(),
                    onError: { error = $0 },
                    onEscape: { Task { _ = await finish(animated: true) } },
                    onCopyNote: { copyFeedbackID = UUID() }
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .id(editorID)
                .disabled(importingImages)
                .overlay(alignment: .topLeading) {
                    if draft.blocks.isEmpty {
                        Text("Paste text or an image…").foregroundStyle(.tertiary).padding(14).allowsHitTesting(false)
                    }
                }
                .accessibilityIdentifier("agent-note-editor")
            }
            .background(AgentNotePaper(color: noteColor))
            .overlay(alignment: .topLeading) {
                if compact {
                    RoundedRectangle(cornerRadius: 1.5).fill(noteColor.opacity(0.65))
                        .frame(width: 32, height: 3)
                        .padding(.leading, 12)
                        .padding(.top, 4)
                        .allowsHitTesting(false)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 13))
            .overlay(RoundedRectangle(cornerRadius: 13).strokeBorder(noteColor.opacity(0.3), lineWidth: 0.5).allowsHitTesting(false))

            #if os(iOS)
                if !compact {
                    RoomNoteEditorStatusReminderRow(
                        reminderDate: $draftReminderDate,
                        supportsDates: access.supportsDates(),
                        now: { now },
                        reminderDisabled: importingImages || choosingImages
                    ) { allowsMultiline in
                        statusControls(note, flexiblePill: true, allowsMultilineStatus: allowsMultiline)
                    }
                }
            #else
                RoomNoteReminderControl(date: $draftReminderDate, supported: access.supportsDates(), now: { now })
                    .disabled(importingImages || choosingImages)
            #endif

            if importingImages {
                HStack {
                    ProgressView("Adding images…")
                    Spacer()
                    Button { imageImport = nil } label: {
                        Text("Cancel")
                            .frame(minWidth: headerButtonSize, minHeight: headerButtonSize)
                            .contentShape(Rectangle())
                    }
                    .accessibilityIdentifier("agent-note-image-cancel")
                }
            }

            editorActionBar(note: note)
        }
        .padding(.horizontal, 16).padding(.bottom, compact ? 6 : 16)
    }

    private func editorPinButton(note: RoomNoteSummary?) -> some View {
        let isPinned = note?.isPinned == true
        let unavailable = noteID != nil && note == nil
        let supported = access.supportsPinning()
        let disabled = unavailable || !supported || !hasContent || note?.isCompleted == true || importingImages || choosingImages || busy || sendingToTerminal
        let helpText = !supported
            ? "Update the Host Mac to pin notes."
            : isPinned ? "Unpin Note" : "Pin Note"
        return Button {
            Task { await togglePin(note) }
        } label: {
            (isPinned ? Symbols.pinFill : Symbols.pin).image
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(isPinned ? Color.orange : .secondary)
                .frame(minWidth: headerButtonSize, minHeight: headerButtonSize)
                .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .disabled(disabled)
        .help(helpText)
        .accessibilityLabel(isPinned ? "Unpin Note" : "Pin Note")
        .accessibilityValue(isPinned ? "Pinned" : "Not pinned")
        .accessibilityHint(helpText)
        .accessibilityIdentifier("agent-note-editor-pin")
    }

    private func editorActionBar(note: RoomNoteSummary?) -> some View {
        let compact = isCompactVerticalEditing
        let buttonSize: CGFloat = compact ? 36 : 44
        return HStack(spacing: 4) {
            Menu {
                Button("Photo Library…") { chooseImages(photos: true) }
                Button("Choose image files…") { chooseImages(photos: false) }
            } label: {
                Label("Add images", symbol: .photoBadgePlus).labelStyle(.iconOnly)
                    .frame(minWidth: buttonSize, minHeight: buttonSize).contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .help(access.supportsImages() ? "Add Images" : "Update the Host Mac to use images in notes.")
            .accessibilityLabel("Add Images")
            .accessibilityIdentifier("agent-note-add-images")
            .disabled(!access.supportsImages() || importingImages || choosingImages)

            #if os(macOS)
                statusControls(note)
            #endif

            Button { copyFeedbackID = copy(draft) ? UUID() : nil } label: {
                Label("Copy", symbol: copyFeedbackID == nil ? .docOnDoc : .checkmark).labelStyle(.iconOnly)
                    .frame(minWidth: buttonSize, minHeight: buttonSize).contentShape(Rectangle())
            }
            .buttonStyle(.borderless).disabled(!hasContent)
            .help(copyFeedbackID == nil ? "Copy Note" : "Copied").accessibilityLabel("Copy Note")
            .accessibilityValue(copyFeedbackID == nil ? "" : "Copied")
            .accessibilityIdentifier("agent-note-editor-copy")
            .overlay(alignment: .top) {
                if copyFeedbackID != nil {
                    Label("Copied", symbol: .checkmark)
                        .font(.caption.weight(.medium))
                        .padding(.horizontal, 10).padding(.vertical, 6)
                        .background(.regularMaterial, in: Capsule())
                        .fixedSize().offset(y: -36)
                        .allowsHitTesting(false)
                        .accessibilityIdentifier("agent-note-copy-feedback")
                        .transition(.opacity)
                }
            }
            .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: copyFeedbackID)

            if let terminalSender {
                let targetAvailable = terminalSender.isAvailable
                Button { Task { await sendCurrentDraftToTerminal() } } label: {
                    Label("Send to Terminal", symbol: .paperplaneFill).labelStyle(.iconOnly)
                        .frame(minWidth: buttonSize, minHeight: buttonSize).contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .disabled(!canSendCurrentDraftToTerminal)
                .help(
                    !targetAvailable
                        ? "Open or select an active terminal here to paste notes."
                        : !draft.images.isEmpty && !terminalSender.canSendImages()
                        ? "Update the Host Mac to paste image notes into this terminal."
                        : "Paste note into the active terminal (without Enter)"
                )
                .accessibilityLabel("Send to Terminal")
                .accessibilityIdentifier("agent-note-editor-send")
            }

            Button(role: .destructive) {
                if let note {
                    activeAlert = .delete(note)
                }
            } label: {
                Symbols.trash.image.frame(minWidth: buttonSize, minHeight: buttonSize).contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .help("Delete Note").accessibilityLabel("Delete Note")
            .accessibilityIdentifier("agent-note-editor-delete")
            .disabled(note == nil || importingImages)

            #if os(iOS)
                if compact {
                    statusControls(note, flexiblePill: true, allowsMultilineStatus: false, controlHeight: buttonSize)
                }
            #endif

            Spacer(minLength: 4)

            Button { Task { _ = await finish(animated: true) } } label: {
                Text("Save & Close")
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .padding(.horizontal, 12)
                    .frame(minWidth: 44, minHeight: compact ? 32 : 36)
            }
            .keyboardShortcut(.return, modifiers: .command)
            .buttonStyle(.borderedProminent)
            .fixedSize(horizontal: true, vertical: false)
            .layoutPriority(2)
            .frame(minWidth: 44, minHeight: buttonSize)
            .contentShape(Rectangle())
            .help("Save & Close").accessibilityLabel("Save & Close")
            .accessibilityIdentifier("agent-note-editor-save")
            .disabled(!hasContent || importingImages || choosingImages)
        }
    }

    @ViewBuilder
    private func statusControls(
        _ note: RoomNoteSummary?,
        flexiblePill: Bool = false,
        allowsMultilineStatus: Bool = false,
        controlHeight: CGFloat = 44
    ) -> some View {
        let unavailable = noteID != nil && note == nil
        RoomNoteEditorStatusControls(
            status: note?.status ?? .active,
            nextActionTitle: nextStatus(for: note).actionTitle,
            previousStatus: previousStatus(for: note),
            unavailable: unavailable,
            disabled: unavailable || !canChangeStatus || !hasContent || importingImages || choosingImages,
            flexibleStatusPill: flexiblePill,
            allowsMultilineStatus: allowsMultilineStatus,
            controlHeight: controlHeight,
            onRevert: { Task { await revertStatus(note) } },
            onAdvance: { Task { await advanceStatus(note) } }
        )
    }

    // MARK: - Cards List / Adaptive Grid

    private var cardsList: some View {
        GeometryReader { geometry in
            let columns = RoomNoteCardNavigation.columns(for: geometry.size.width)
            let currentVisible = visibleNotes
            let colorIndexByID = Dictionary(notes.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { first, _ in first })
            VStack(spacing: 0) {
                if currentVisible.isEmpty {
                    emptyListView
                } else {
                    #if os(macOS)
                        let reminderDate: Date = if !showingDone, hasActiveReminder {
                            {
                                var resolvedCalendar = calendar
                                resolvedCalendar.timeZone = timeZone
                                return resolvedCalendar.startOfDay(for: reminderClockDate ?? now)
                            }()
                        } else {
                            .distantPast
                        }
                        macCardsGrid(
                            notes: currentVisible,
                            colorIndexByID: colorIndexByID,
                            columns: columns,
                            reminderNow: reminderDate
                        )
                        .background {
                            if !showingDone, hasActiveReminder {
                                TimelineView(.periodic(from: .now, by: 60)) { context in
                                    Color.clear
                                        .onChange(of: context.date, initial: true) { _, date in
                                            reminderClockDate = date
                                        }
                                }
                            }
                        }
                    #else
                        ScrollViewReader { proxy in
                            ScrollView {
                                LazyVStack(spacing: 10) {
                                    ForEach(Array(currentVisible.enumerated()), id: \.element.id) { index, note in
                                        noteCardItem(
                                            note: note,
                                            index: index,
                                            colorIndex: colorIndexByID[note.id] ?? index,
                                            compactList: true
                                        )
                                        .id(note.id)
                                    }
                                }
                                .padding(.horizontal, 16)
                                .padding(.vertical, 6)
                            }
                            .id(showingDone)
                            .scrollDisabled(editing)
                            .onChange(of: scrollSelectionNonce) { _, _ in
                                guard !editing, currentVisible.indices.contains(selectedIndex) else { return }
                                let targetID = currentVisible[selectedIndex].id
                                if reduceMotion {
                                    proxy.scrollTo(targetID)
                                } else {
                                    withAnimation(.easeOut(duration: 0.15)) {
                                        proxy.scrollTo(targetID)
                                    }
                                }
                            }
                        }
                    #endif
                }
                listFooterBar
            }
            .focusable(!editing).focused($listFocused).focusEffectDisabled()
            .onKeyPress(.leftArrow) {
                guard !editing else { return .ignored }
                moveSelection(.left, columns: columns)
                return .handled
            }
            .onKeyPress(.rightArrow) {
                guard !editing else { return .ignored }
                moveSelection(.right, columns: columns)
                return .handled
            }
            .onKeyPress(.upArrow) {
                guard !editing else { return .ignored }
                moveSelection(.up, columns: columns)
                return .handled
            }
            .onKeyPress(.downArrow) {
                guard !editing else { return .ignored }
                moveSelection(.down, columns: columns)
                return .handled
            }
            .onKeyPress(.return) {
                guard !editing, !visibleNotes.isEmpty, activeAlert == nil, contentRequest == nil else { return .ignored }
                open(visibleNotes[min(selectedIndex, visibleNotes.count - 1)])
                return .handled
            }
            .onChange(of: columns, initial: true) { _, value in
                gridColumns = value
            }
            .onChange(of: editing) { _, isEditing in
                if isEditing {
                    listFocused = false
                }
            }
            .onAppear {
                if !editing, presented, contentRequest == nil {
                    listFocused = true
                }
            }
            .task(id: ListFocusID(editing: editing, showingDone: showingDone, presented: presented, hasNotes: !visibleNotes.isEmpty, requestingContent: contentRequest != nil)) {
                await Task.yield()
                guard !Task.isCancelled, !editing, presented, contentRequest == nil else { return }
                listFocused = true
            }
        }
    }

    private var emptyListView: some View {
        VStack(spacing: 14) {
            (showingDone ? Symbols.checkmarkCircle : Symbols.noteText).image
                .font(.system(size: 36, weight: .light))
                .foregroundStyle(.secondary)
            Text(showingDone ? "No done notes yet" : "No active notes")
                .font(.headline)
            Text(showingDone ? "Completed notes stay here until you restore them." : "Paste text or an image to keep with this workspace.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            HStack(spacing: 10) {
                if !showingDone {
                    Button { Task { await beginNew() } } label: {
                        Label("New Note", symbol: .noteTextBadgePlus)
                    }
                    .buttonStyle(.borderedProminent)
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
                    if doneCount > 0 {
                        Button("View \(doneCount) Done") {
                            changeFilter(showingDone: true)
                        }
                        .buttonStyle(.bordered)
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                    }
                }
            }
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var listFooterBar: some View {
        HStack(spacing: 10) {
            Text(showingDone ? "\(visibleNotes.count) done notes" : "\(visibleNotes.count) notes")
                .font(.caption).foregroundStyle(.secondary).lineLimit(1)
            Spacer()
            Button { Task { await beginNew() } } label: {
                Label("New Note", symbol: .noteTextBadgePlus)
                    .font(.subheadline.weight(.medium))
            }
            .buttonStyle(.borderedProminent)
            .frame(minWidth: 44, minHeight: 44)
            .contentShape(Rectangle())
            .accessibilityIdentifier("agent-notes-footer-new")
            .disabled(importingImages || choosingImages)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    #if os(macOS)
        private func macCardsGrid(
            notes currentVisible: [RoomNoteSummary],
            colorIndexByID: [UUID: Int],
            columns: Int,
            reminderNow: Date
        ) -> some View {
            RoomNotesCollectionView(
                configuration: .init(
                    notes: currentVisible,
                    colorIndexByID: colorIndexByID,
                    showingDone: showingDone,
                    selectedIndex: min(selectedIndex, max(0, currentVisible.count - 1)),
                    scrollSelectionNonce: scrollSelectionNonce,
                    columns: columns,
                    isActive: !editing && presented,
                    isEnabled: !editing && contentRequest == nil && !busy && !sendingToTerminal,
                    canChangeStatus: canChangeStatus,
                    supportsStatus: access.supportsStatus(),
                    supportsPinning: access.supportsPinning(),
                    hasTerminalSender: terminalSender != nil,
                    terminalAvailable: terminalSender?.isAvailable ?? false,
                    terminalCanSendImages: terminalSender?.canSendImages() ?? false,
                    reduceMotion: reduceMotion,
                    reminderNow: reminderNow,
                    calendar: calendar,
                    timeZone: timeZone
                ),
                thumbnailCache: thumbnailCache,
                callbacks: .init(
                    fetchThumbnail: access.thumbnail,
                    onOpen: { open($0) },
                    onCopy: { contentRequest = .init(note: $0, purpose: .copy) },
                    onSendToTerminal: { sendCardToTerminal($0) },
                    onAdvance: { note in Task { await advanceStatus(note) } },
                    onRevert: { note in Task { await revertStatus(note) } },
                    onTogglePin: { note in Task { await togglePin(note) } },
                    onDelete: { activeAlert = .delete($0) }
                )
            )
        }
    #endif

    #if !os(macOS)
        private func noteCardItem(note: RoomNoteSummary, index: Int, colorIndex: Int, compactList: Bool) -> some View {
            let isSelected = selectedIndex == index
            let previous = previousStatus(for: note)
            return Button { open(note) } label: {
                AgentNoteCard(
                    note: note,
                    colorIndex: colorIndex,
                    selected: isSelected,
                    compactList: compactList,
                    hasRevertAction: previous != nil,
                    thumbnailCache: thumbnailCache,
                    thumbnail: access.thumbnail
                )
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Note \(index + 1): \(String(note.preview.prefix(100)))")
            .accessibilityHint("Open and select all text")
            .accessibilityValue(noteAccessibilityValue(note, selected: isSelected))
            .accessibilityIdentifier("agent-note-open-\(note.id)")
            .accessibilityActions {
                if !note.isCompleted, access.supportsPinning() {
                    Button(note.isPinned ? "Unpin Note" : "Pin Note") {
                        Task { await togglePin(note) }
                    }
                }
                if let previous {
                    Button(previous.revertActionTitle) {
                        Task { await revertStatus(note) }
                    }
                }
                if let terminalSender {
                    Button("Send to Terminal") {
                        sendCardToTerminal(note)
                    }
                    .disabled(!terminalSender.isAvailable || (note.imageID != nil && !terminalSender.canSendImages()))
                }
            }
            .overlay(alignment: .topTrailing) {
                if !note.isCompleted {
                    let pinSupported = access.supportsPinning()
                    let pinTitle = note.isPinned ? "Unpin Note" : "Pin Note"
                    Button {
                        Task { await togglePin(note) }
                    } label: {
                        (note.isPinned ? Symbols.pinFill : Symbols.pin).image
                            .font(.system(size: 14, weight: .medium))
                            .foregroundStyle(note.isPinned ? Color.orange : .secondary)
                            .frame(
                                width: RoomNoteCompactCardMetrics.pinButtonSize,
                                height: RoomNoteCompactCardMetrics.pinButtonSize
                            )
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(!pinSupported || busy || sendingToTerminal)
                    .help(pinSupported ? pinTitle : "Update the Host Mac to pin notes.")
                    .accessibilityLabel(pinTitle)
                    .accessibilityValue(note.isPinned ? "Pinned" : "Not pinned")
                    .accessibilityIdentifier("agent-note-pin-\(note.id)")
                    .padding(RoomNoteCompactCardMetrics.pinTopPadding)
                }
            }
            .overlay(alignment: .bottomTrailing) {
                RoomNoteCardStatusOverlay(
                    status: note.status,
                    nextActionTitle: nextStatus(for: note).actionTitle,
                    previousStatus: previous,
                    noteID: note.id,
                    canChangeStatus: canChangeStatus,
                    onRevert: { Task { await revertStatus(note) } },
                    onAdvance: { Task { await advanceStatus(note) } }
                )
            }
            .contextMenu {
                Button("Open") { open(note) }
                Button("Copy") { contentRequest = .init(note: note, purpose: .copy) }
                if let terminalSender {
                    Button { sendCardToTerminal(note) } label: {
                        Label("Send to Terminal", symbol: .paperplaneFill)
                    }
                    .disabled(!terminalSender.isAvailable || (note.imageID != nil && !terminalSender.canSendImages()))
                }
                Divider()
                if !note.isCompleted {
                    Button { Task { await togglePin(note) } } label: {
                        Label(note.isPinned ? "Unpin Note" : "Pin Note", symbol: note.isPinned ? .pinSlash : .pin)
                    }
                    .disabled(!access.supportsPinning())
                }
                Button(nextStatus(for: note).actionTitle) { Task { await advanceStatus(note) } }
                    .disabled(!canChangeStatus)
                if let previous {
                    Button { Task { await revertStatus(note) } } label: {
                        Label(previous.revertActionTitle, symbol: .annotationUndo)
                    }
                    .disabled(!canChangeStatus)
                }
                Button("Delete", role: .destructive) { activeAlert = .delete(note) }
            }
        }
    #endif

    // MARK: - Actions & Data Flow

    private func chooseImages(photos: Bool) {
        guard access.supportsImages(), !importingImages, !choosingImages else { return }
        imagePickerEditorID = editorID
        if photos {
            showingPhotoLibrary = true
        } else {
            showingImageFiles = true
        }
    }

    private func receiveImages(_ sources: [AgentWorkflowImageSource]) {
        guard !sources.isEmpty, imagePickerEditorID == editorID, editing, presented, !importingImages else { return }
        guard access.supportsImages() else {
            error = "Update the Host Mac to use images in notes."
            return
        }
        error = nil
        imageImport = .init(editorID: editorID, sources: sources)
    }

    #if !os(macOS)
        private func noteAccessibilityValue(_ note: RoomNoteSummary, selected: Bool) -> String {
            var value = note.status.title
            if note.isPinned {
                value += ", Pinned"
            }
            if let date = note.reminderDate {
                value += ", Reminder date: \(date.description)"
            }
            if selected {
                value += ", Selected"
            }
            return value
        }
    #endif

    private func matchesCurrentRevision(_ revision: UUID?) -> Bool {
        guard let revision, snapshotRevision != nil else { return false }
        return revision == snapshotRevision
            || revision == refreshBaseRevision
            || acknowledgedWriteRevisions.contains(revision)
    }

    private func reload(force: Bool = false) async {
        let currentRevision = access.revision()
        if !force, didLoad, error == nil, loadError == nil, matchesCurrentRevision(currentRevision) {
            if currentRevision == snapshotRevision {
                acknowledgedWriteRevisions.removeAll()
                refreshBaseRevision = snapshotRevision
            }
            return
        }
        if force || error != nil || loadError != nil {
            access.invalidateCatalog()
            if force, !didLoad, !editing {
                loading = true
            }
            if force {
                loadError = nil
            }
        }
        do {
            try await updateNotes(.list)
            didLoad = true
            loadError = nil
            // Auto-enter New Note at most once when opening Notes on a Room with no notes or zero active notes.
            if !editing, !didApplyInitialEmptyAutoNew {
                didApplyInitialEmptyAutoNew = true
                if notes.isEmpty || (!showingDone && activeCount == 0) {
                    noteID = nil
                    originalContent = nil
                    originalReminderDate = nil
                    draftReminderDate = nil
                    pendingID = UUID()
                    draft = RoomNoteContent()
                    showingDone = false
                    editing = true
                    editorID = UUID()
                }
            }
        } catch {
            guard !Task.isCancelled else { return }
            loadError = error.localizedDescription
        }
        loading = false
    }

    private func moveSelection(_ direction: RoomNoteCardNavigation.Direction, columns: Int) {
        guard let next = RoomNoteCardNavigation.move(from: selectedIndex, direction: direction, count: visibleNotes.count, columns: columns) else { return }
        selectedIndex = next
        scrollSelectionNonce &+= 1
    }

    @discardableResult
    private func copy(_ content: RoomNoteContent) -> Bool {
        do {
            try clipboard.write(content)
            copyError = nil
            return true
        } catch {
            copyError = error.localizedDescription
            return false
        }
    }

    private func copySelectedNote() {
        guard !editing, !visibleNotes.isEmpty, !busy, !sendingToTerminal, presented, contentRequest == nil else { return }
        contentRequest = .init(note: visibleNotes[min(selectedIndex, visibleNotes.count - 1)], purpose: .copy)
    }

    private func sendCardToTerminal(_ note: RoomNoteSummary) {
        guard !busy, !sendingToTerminal, presented, contentRequest == nil else { return }
        guard let target = terminalSender?.lockTarget() else {
            error = "No active terminal is available here."
            return
        }
        if note.imageID != nil, !target.canSendImages {
            error = "Update the Host Mac to paste image notes into this terminal."
            return
        }
        error = nil
        contentRequest = .init(note: note, purpose: .sendToTerminal(target))
    }

    private func sendCurrentDraftToTerminal() async {
        guard editing, hasContent, !busy, !sendingToTerminal, presented, !importingImages, !choosingImages else { return }
        // Lock the target Host/Room/Pane/Epoch BEFORE async saveDraft() runs.
        guard let lockedTarget = terminalSender?.lockTarget() else {
            error = "No active terminal is available here."
            return
        }
        let contentToSend = draft
        do {
            try RoomNoteTerminalPaste.validate(contentToSend)
            guard contentToSend.images.isEmpty || lockedTarget.canSendImages else {
                throw RoomNotesWire.Failure("Update the Host Mac to paste image notes into this terminal.")
            }
        } catch {
            self.error = error.localizedDescription
            return
        }

        busy = true
        let saved = await saveDraft()
        busy = false
        guard saved else { return }

        prepareAndSendToTerminal(content: draft, target: lockedTarget)
    }

    private func prepareAndSendToTerminal(content: RoomNoteContent, target: RoomNoteTerminalTarget) {
        do {
            try RoomNoteTerminalPaste.validate(content)
            guard content.images.isEmpty || target.canSendImages else {
                throw RoomNotesWire.Failure("Update the Host Mac to paste image notes into this terminal.")
            }
        } catch {
            self.error = error.localizedDescription
            return
        }

        let pending = PendingTerminalSend(content: content, target: target)
        if RoomNoteTerminalPaste.containsNewline(content), preferences.optionalBool(Self.confirmedMultilinePasteKey) != true {
            activeAlert = .multilinePaste(pending)
            return
        }
        terminalSendRequest = pending
    }

    private func executeLockedTerminalSend(content: RoomNoteContent, target: RoomNoteTerminalTarget) async {
        guard !busy, presented else { return }
        busy = true
        defer { busy = false }
        do {
            try await target.send(content)
            error = nil
            presented = false
            close()
        } catch is CancellationError where Task.isCancelled {
            return
        } catch {
            // Keep the editor/list open and retain the note untouched on send failure.
            self.error = error.localizedDescription
        }
    }

    private func changeFilter(showingDone: Bool) {
        self.showingDone = showingDone
        selectedIndex = 0
        scrollSelectionNonce &+= 1
    }

    private func updateNotes(_ operation: ManageRoomNotes.Operation) async throws {
        let observedRevision = access.revision()
        let loaded = try await access.load(operation)
        try Task.checkCancellation()
        applyLoadedNotes(loaded, observedRevision: observedRevision, isMutation: operation.isMutation)
    }

    private func updateNotesBatch(_ operations: [ManageRoomNotes.Operation]) async throws {
        let observedRevision = access.revision()
        let loaded: RoomNotesAccess.LoadedCatalog
        if let loadBatch = access.loadBatch {
            loaded = try await loadBatch(operations)
        } else {
            var latest: RoomNotesAccess.LoadedCatalog?
            for operation in operations {
                latest = try await access.load(operation)
            }
            guard let latest else { return }
            loaded = latest
        }
        try Task.checkCancellation()
        applyLoadedNotes(
            loaded,
            observedRevision: observedRevision,
            isMutation: operations.contains(where: \.isMutation)
        )
    }

    private func applyLoadedNotes(
        _ loaded: RoomNotesAccess.LoadedCatalog,
        observedRevision: UUID?,
        isMutation: Bool
    ) {
        let selectedID = !editing && visibleNotes.indices.contains(selectedIndex) ? visibleNotes[selectedIndex].id : nil
        notes = loaded.notes
        thumbnailCache.prune(retaining: Set(loaded.notes.compactMap(\.imageID)))
        if let selectedID, let index = visibleNotes.firstIndex(where: { $0.id == selectedID }) {
            selectedIndex = index
        } else {
            selectedIndex = min(selectedIndex, max(0, visibleNotes.count - 1))
        }
        if isMutation {
            if let previous = snapshotRevision, previous != loaded.revision, !acknowledgedWriteRevisions.contains(previous) {
                acknowledgedWriteRevisions.append(previous)
                if acknowledgedWriteRevisions.count > 16 {
                    acknowledgedWriteRevisions.removeFirst(acknowledgedWriteRevisions.count - 16)
                }
            }
            if let revision = loaded.revision {
                acknowledgedWriteRevisions.removeAll { $0 == revision }
            }
        } else {
            acknowledgedWriteRevisions.removeAll()
        }
        snapshotRevision = loaded.revision
        refreshBaseRevision = observedRevision
        didLoad = true
    }

    private var hasUnsavedDraftChanges: Bool {
        guard editing, hasContent else { return false }
        return draft != originalContent || draftReminderDate != originalReminderDate
    }

    private func saveDraft() async -> Bool {
        guard !importingImages, !choosingImages else { return false }
        guard access.isAvailable() else {
            close()
            return false
        }
        guard editing, hasContent else { return true }
        let contentChanged = draft != originalContent
        let dateChanged = draftReminderDate != originalReminderDate
        guard contentChanged || dateChanged else { return true }
        do {
            let id = noteID ?? pendingID
            let content = draft
            let reminderDate = draftReminderDate
            guard !dateChanged || access.supportsDates() else { throw RoomNotesWire.Failure("Update the Host Mac to set note reminder dates.") }
            var contentOperation: ManageRoomNotes.Operation?
            if contentChanged {
                if content.images.isEmpty, originalContent?.images.isEmpty != false {
                    contentOperation = .save(id: id, text: content.plainText, expectedText: originalContent?.plainText)
                } else {
                    guard access.supportsImages() else { throw RoomNotesWire.Failure("Update the Host Mac to use images in notes.") }
                    contentOperation = .saveContent(id: id, content: content, expectedContent: originalContent)
                }
            }
            if let contentOperation, dateChanged, access.loadBatch != nil {
                try await updateNotesBatch([
                    contentOperation,
                    .setReminderDate(id: id, date: reminderDate, expectedDate: originalReminderDate),
                ])
                noteID = id
                originalContent = content
                originalReminderDate = reminderDate
            } else {
                if let contentOperation {
                    try await updateNotes(contentOperation)
                    noteID = id
                    originalContent = content
                }
                if dateChanged {
                    try await updateNotes(.setReminderDate(id: id, date: reminderDate, expectedDate: originalReminderDate))
                    originalReminderDate = reminderDate
                }
            }
            let dateUnchanged = draftReminderDate == reminderDate
            if !dateChanged, dateUnchanged {
                originalReminderDate = notes.first(where: { $0.id == id })?.reminderDate
                draftReminderDate = originalReminderDate
            }
            error = nil
            return draft == content && dateUnchanged
        } catch {
            self.error = error.localizedDescription
            return false
        }
    }

    private var canDiscardUnsavedDraft: Bool {
        guard editing else { return false }
        if noteID == nil {
            return hasContent
        }
        return hasUnsavedDraftChanges && (error != nil || loadError != nil)
    }

    private func awaitActiveMutation() async -> Bool {
        while let pending = activeMutation.task {
            let succeeded = await pending.value
            guard succeeded else { return false }
        }
        return true
    }

    @discardableResult
    private func runMutation(_ work: @escaping @MainActor () async -> Bool) async -> Bool {
        guard !busy, !sendingToTerminal else { return false }
        busy = true
        let task = Task<Bool, Never> { @MainActor in
            defer {
                activeMutation.task = nil
                busy = false
            }
            return await work()
        }
        activeMutation.task = task
        return await task.value
    }

    private func finish(animated _: Bool) async -> Bool {
        guard await awaitActiveMutation() else { return false }
        guard !busy, !sendingToTerminal else { return false }
        contentRequest = nil
        activeAlert = nil
        if !presented {
            close()
            return true
        }
        guard !importingImages, !choosingImages else { return false }
        if !hasUnsavedDraftChanges {
            presented = false
            close()
            return true
        }
        return await runMutation {
            guard await saveDraft() else { return false }
            presented = false
            close()
            return true
        }
    }

    private func saveInPlace() async {
        guard presented else { return }
        await runMutation {
            await saveDraft()
        }
    }

    private func discardUnsavedDraft() {
        guard canDiscardUnsavedDraft, !busy, !sendingToTerminal, !importingImages, !choosingImages else { return }
        if noteID != nil {
            if let note = notes.first(where: { $0.id == noteID }) {
                applyListFilterOnEditorExit(for: note)
            }
            returnToActiveOnExit = false
            draft = originalContent ?? RoomNoteContent()
            draftReminderDate = originalReminderDate
            error = nil
            editing = false
            if notes.isEmpty {
                presented = false
                close()
            } else {
                listFocused = true
            }
            return
        }
        returnToActiveOnExit = false
        didApplyInitialEmptyAutoNew = true
        draft = RoomNoteContent()
        draftReminderDate = nil
        originalContent = nil
        originalReminderDate = nil
        pendingID = UUID()
        error = nil
        if notes.isEmpty {
            presented = false
            close()
        } else {
            reconcileListFilterAfterCancelledNewNote()
            editing = false
            listFocused = true
        }
    }

    @discardableResult
    private func beginNew() async -> Bool {
        guard await awaitActiveMutation() else { return false }
        return await runMutation {
            contentRequest = nil
            activeAlert = nil
            didApplyInitialEmptyAutoNew = true
            guard await saveDraft() else { return false }
            returnToActiveOnExit = false
            noteID = nil
            originalContent = nil
            originalReminderDate = nil
            draftReminderDate = nil
            pendingID = UUID()
            draft = RoomNoteContent()
            editing = true
            editorID = UUID()
            error = nil
            return true
        }
    }

    @discardableResult
    private func showList(suppressEmptyAutoNew: Bool = true) async -> Bool {
        guard await awaitActiveMutation() else { return false }
        return await runMutation {
            if suppressEmptyAutoNew {
                didApplyInitialEmptyAutoNew = true
            }
            guard await saveDraft() else { return false }
            if editing, let note = notes.first(where: { $0.id == noteID }) {
                applyListFilterOnEditorExit(for: note)
            } else if editing, !hasContent {
                reconcileListFilterAfterCancelledNewNote()
            }
            returnToActiveOnExit = false
            editing = false
            listFocused = true
            return true
        }
    }

    private func applyListFilterOnEditorExit(for note: RoomNoteSummary) {
        let targetShowingDone = showingDone && !returnToActiveOnExit && note.isCompleted
        if showingDone != targetShowingDone {
            showingDone = targetShowingDone
            selectedIndex = 0
        }
        if let index = visibleNotes.firstIndex(where: { $0.id == note.id }) {
            selectedIndex = index
        } else {
            selectedIndex = min(selectedIndex, max(0, visibleNotes.count - 1))
        }
    }

    private func reconcileListFilterAfterCancelledNewNote() {
        let targetShowingDone = if activeCount == 0, doneCount > 0 {
            true
        } else if doneCount == 0 {
            false
        } else {
            showingDone
        }
        if showingDone != targetShowingDone {
            showingDone = targetShowingDone
            selectedIndex = 0
        } else {
            selectedIndex = min(selectedIndex, max(0, visibleNotes.count - 1))
        }
    }

    private func open(_ note: RoomNoteSummary) {
        guard contentRequest == nil, !sendingToTerminal else { return }
        contentRequest = .init(note: note, purpose: .open)
    }

    private func openContent(_ note: RoomNote) {
        didApplyInitialEmptyAutoNew = true
        returnToActiveOnExit = false
        originalContent = note.content
        originalReminderDate = note.reminderDate
        draftReminderDate = note.reminderDate
        noteID = note.id
        draft = note.content
        editorID = UUID()
        editing = true
    }

    private func deleteNote(_ note: RoomNoteSummary) async {
        await runMutation {
            do {
                try await updateNotes(.delete(id: note.id))
                if noteID == note.id {
                    didApplyInitialEmptyAutoNew = true
                    returnToActiveOnExit = false
                    noteID = nil
                    originalContent = nil
                    originalReminderDate = nil
                    draftReminderDate = nil
                    draft = .init()
                    pendingID = UUID()
                    editing = false
                }
                error = nil
                return true
            } catch {
                self.error = error.localizedDescription
                return false
            }
        }
    }

    private func advanceStatus(_ selectedNote: RoomNoteSummary?) async {
        guard canChangeStatus else { return }
        let expectedStatus = selectedNote?.status ?? .active
        let targetStatus = nextStatus(for: selectedNote)
        await applyStatusTransition(
            selectedNote: selectedNote,
            expectedStatus: expectedStatus,
            targetStatus: targetStatus,
            useStatusOperation: access.supportsStatus()
        )
    }

    private func revertStatus(_ selectedNote: RoomNoteSummary?) async {
        guard let selectedNote, let targetStatus = previousStatus(for: selectedNote) else { return }
        await applyStatusTransition(
            selectedNote: selectedNote,
            expectedStatus: selectedNote.status,
            targetStatus: targetStatus,
            useStatusOperation: true
        )
    }

    private func applyStatusTransition(
        selectedNote: RoomNoteSummary?,
        expectedStatus: RoomNoteStatus,
        targetStatus: RoomNoteStatus,
        useStatusOperation: Bool
    ) async {
        guard presented, !importingImages, !choosingImages, contentRequest == nil else { return }
        await runMutation {
            if editing {
                guard await saveDraft() else { return false }
            }
            let targetID = selectedNote?.id ?? noteID
            guard let targetID, let note = notes.first(where: { $0.id == targetID }) else { return true }
            // Stop if another device already reached the target or moved the note to a conflicting state.
            guard note.status == expectedStatus else {
                if editing {
                    noteID = note.id
                    originalReminderDate = note.reminderDate
                    draftReminderDate = note.reminderDate
                    error = nil
                }
                return true
            }
            guard useStatusOperation ? access.supportsStatus() : access.supportsCompletion() else { return true }
            let operation: ManageRoomNotes.Operation = useStatusOperation
                ? .setStatus(id: note.id, status: targetStatus)
                : .setCompleted(id: note.id, completed: targetStatus == .done)
            do {
                try await updateNotes(operation)
                if editing {
                    // Keep the user in the editor with updated status and draft preserved.
                    returnToActiveOnExit = targetStatus == .done
                    noteID = note.id
                    originalReminderDate = notes.first(where: { $0.id == note.id })?.reminderDate
                    draftReminderDate = originalReminderDate
                } else if presented {
                    listFocused = true
                }
                error = nil
                return true
            } catch {
                self.error = error.localizedDescription
                return false
            }
        }
    }

    private func togglePin(_ selectedNote: RoomNoteSummary?) async {
        guard presented, !importingImages, !choosingImages, contentRequest == nil else { return }
        await runMutation {
            if editing {
                guard await saveDraft() else { return false }
            }
            let targetID = selectedNote?.id ?? noteID
            guard let targetID, let note = notes.first(where: { $0.id == targetID }) else { return true }
            guard !note.isCompleted, access.supportsPinning() else { return true }
            if let selectedNote, note.isPinned != selectedNote.isPinned {
                return true
            }
            do {
                try await updateNotes(.setPinned(id: note.id, pinned: !note.isPinned))
                if editing {
                    noteID = note.id
                    originalReminderDate = notes.first(where: { $0.id == note.id })?.reminderDate
                    draftReminderDate = originalReminderDate
                } else if presented {
                    listFocused = true
                }
                error = nil
                return true
            } catch {
                self.error = error.localizedDescription
                return false
            }
        }
    }
}

@MainActor
struct RoomNoteEditorStatusReminderRow<StatusControls: View>: View {
    @Binding var reminderDate: RoomNoteDate?
    let supportsDates: Bool
    let now: () -> Date
    let reminderDisabled: Bool
    @ViewBuilder let statusControls: (_ allowsMultilineStatus: Bool) -> StatusControls

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) {
                RoomNoteReminderControl(date: $reminderDate, supported: supportsDates, now: now)
                    .disabled(reminderDisabled)
                    .fixedSize(horizontal: true, vertical: false)
                Spacer(minLength: 8)
                HStack(spacing: 6) {
                    statusControls(false)
                }
                .fixedSize(horizontal: true, vertical: false)
            }
            VStack(alignment: .trailing, spacing: 6) {
                RoomNoteReminderControl(date: $reminderDate, supported: supportsDates, now: now)
                    .disabled(reminderDisabled)
                HStack(spacing: 6) {
                    Spacer(minLength: 0)
                    statusControls(true)
                }
            }
        }
    }
}

@MainActor
struct RoomNoteEditorStatusControls: View {
    let status: RoomNoteStatus
    let nextActionTitle: String
    let previousStatus: RoomNoteStatus?
    let unavailable: Bool
    let disabled: Bool
    var flexibleStatusPill = false
    var allowsMultilineStatus = false
    var controlHeight: CGFloat = 44
    let onRevert: () -> Void
    let onAdvance: () -> Void

    var body: some View {
        if let previousStatus {
            Button(action: onRevert) {
                Label(previousStatus.revertActionTitle, symbol: .annotationUndo).labelStyle(.iconOnly)
                    .foregroundStyle(.secondary)
                    .frame(minWidth: 30, minHeight: 26)
                    .background(Color.primary.opacity(0.08), in: RoundedRectangle(cornerRadius: 7))
                    .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(.primary.opacity(0.12), lineWidth: 0.5))
                    .frame(minWidth: controlHeight, minHeight: controlHeight)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .opacity(disabled ? 0.45 : 1)
            .disabled(disabled)
            .help(previousStatus.revertActionTitle)
            .accessibilityLabel("Previous Status")
            .accessibilityValue(previousStatus.title)
            .accessibilityHint(previousStatus.revertActionTitle)
            .accessibilityIdentifier("agent-note-editor-revert-status")
        }
        let title = unavailable ? "Unavailable" : status.title
        let hint = unavailable ? "This note is no longer available. You can still copy your draft." : nextActionTitle
        if flexibleStatusPill {
            Button(action: onAdvance) {
                Label(title, symbol: unavailable ? .exclamationmarkTriangle : status.symbol)
                    .lineLimit(allowsMultilineStatus ? nil : 1)
                    .truncationMode(.tail)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 10)
                    .padding(.vertical, controlHeight < 44 ? 4 : 6)
                    .background(Color.primary.opacity(0.08), in: RoundedRectangle(cornerRadius: 7))
                    .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(.primary.opacity(0.12), lineWidth: 0.5))
                    .frame(minWidth: controlHeight, minHeight: controlHeight)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .layoutPriority(allowsMultilineStatus ? 0 : 1)
            .opacity(disabled ? 0.45 : 1)
            .disabled(disabled)
            .help(hint)
            .accessibilityLabel("Note Status")
            .accessibilityValue(title)
            .accessibilityHint(hint)
            .accessibilityIdentifier("agent-note-editor-done")
        } else {
            Button(action: onAdvance) {
                Label(title, symbol: unavailable ? .exclamationmarkTriangle : status.symbol)
                    .lineLimit(1)
            }
            .buttonStyle(.bordered).tint(.secondary)
            .frame(minWidth: controlHeight, minHeight: controlHeight)
            .contentShape(Rectangle())
            .disabled(disabled)
            .help(hint)
            .accessibilityLabel("Note Status")
            .accessibilityValue(title)
            .accessibilityHint(hint)
            .accessibilityIdentifier("agent-note-editor-done")
        }
    }
}

@MainActor
struct RoomNoteCardStatusOverlay: View {
    let status: RoomNoteStatus
    let nextActionTitle: String
    let previousStatus: RoomNoteStatus?
    let noteID: UUID
    let canChangeStatus: Bool
    let onRevert: () -> Void
    let onAdvance: () -> Void

    var body: some View {
        HStack(spacing: 2) {
            if let previousStatus {
                Button(action: onRevert) {
                    Symbols.arrowUturnBackwardCircle.image
                        .font(.system(size: 22, weight: .medium))
                        .foregroundStyle(.secondary)
                        .background(.background.opacity(0.85), in: Circle())
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(previousStatus.revertActionTitle)
                .accessibilityLabel("Previous Status")
                .accessibilityValue(previousStatus.title)
                .accessibilityHint(previousStatus.revertActionTitle)
                .accessibilityIdentifier("agent-note-revert-\(noteID)")
            }
            Button(action: onAdvance) {
                status.symbol.image
                    .font(.system(size: 22, weight: .medium))
                    .foregroundStyle(.secondary)
                    .background(.background.opacity(0.85), in: Circle())
                    .frame(
                        width: RoomNoteCompactCardMetrics.statusButtonSize,
                        height: RoomNoteCompactCardMetrics.statusButtonSize
                    )
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!canChangeStatus)
            .help(canChangeStatus ? nextActionTitle : "Update the Host Mac to change note status.")
            .accessibilityLabel("Note Status")
            .accessibilityValue(status.title)
            .accessibilityHint(nextActionTitle)
            .accessibilityIdentifier("agent-note-done-\(noteID)")
        }
        .padding(RoomNoteCompactCardMetrics.statusBottomPadding)
    }
}

enum RoomNoteCompactCardMetrics {
    static let minimumHeight: CGFloat = 100
    static let pinButtonSize: CGFloat = 44
    static let pinTopPadding: CGFloat = 2
    static let statusButtonSize: CGFloat = 44
    static let statusBottomPadding: CGFloat = 4

    static var pinVerticalRange: ClosedRange<CGFloat> {
        pinTopPadding...(pinTopPadding + pinButtonSize)
    }

    static func statusVerticalRange(cardHeight: CGFloat = minimumHeight) -> ClosedRange<CGFloat> {
        (cardHeight - statusBottomPadding - statusButtonSize)...(cardHeight - statusBottomPadding)
    }
}

struct AgentNoteCard: View {
    let note: RoomNoteSummary
    let colorIndex: Int
    var selected = false
    var compactList = false
    var hasRevertAction = false
    var thumbnailCache: RoomNoteDecodedThumbnailCache?
    let thumbnail: (RoomNoteSummary) async throws -> RoomNoteImage?

    @Environment(\.calendar) private var calendar
    @Environment(\.timeZone) private var timeZone

    var body: some View {
        if note.reminderDate != nil, !note.isCompleted {
            TimelineView(.periodic(from: .now, by: 60)) { context in
                card(at: context.date)
            }
        } else {
            card(at: .distantPast)
        }
    }

    private func card(at now: Date) -> some View {
        var calendar = calendar
        calendar.timeZone = timeZone
        let due = note.isReminderDue(at: now, calendar: calendar)
        let color: Color = due ? .red : note.status == .pendingAcceptance ? .gray : AgentNotePalette.color(at: colorIndex)
        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                RoundedRectangle(cornerRadius: 2).fill(color.opacity(0.65)).frame(width: 28, height: 4)
                Spacer()
                if note.status == .pendingAcceptance {
                    Text(note.status.title)
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.primary.opacity(0.06), in: Capsule())
                        .lineLimit(1)
                }
                if !note.isCompleted {
                    Color.clear.frame(width: 30, height: 1)
                }
            }
            if note.imageID != nil {
                let previewHeight: CGFloat = compactList ? 120 : 96
                AgentNotePreview(note: note, thumbnailCache: thumbnailCache, thumbnail: thumbnail)
                    .frame(maxWidth: .infinity, minHeight: previewHeight, maxHeight: previewHeight)
            }
            Text(note.preview)
                .font(.system(size: 14))
                .foregroundStyle(.primary)
                .strikethrough(note.isCompleted)
                .lineLimit(compactList ? (note.imageID == nil ? 5 : 3) : (note.imageID == nil ? 6 : 3))
                .frame(maxWidth: .infinity, alignment: .topLeading)
            if !compactList {
                Spacer(minLength: 0)
            }
            HStack(spacing: 8) {
                if let date = note.reminderDate {
                    HStack(spacing: 4) {
                        Label(date.description, symbol: .calendar)
                        if due {
                            Text("Due").fontWeight(.semibold)
                        }
                    }
                    .font(.caption2).foregroundStyle(due ? Color.primary : .secondary)
                    .lineLimit(1)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("Reminder date: \(date.description)\(due ? ", Due" : "")")
                    .accessibilityIdentifier("agent-note-card-reminder")
                }
                Text(note.updatedAt, style: .date).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                Spacer(minLength: hasRevertAction ? 86 : 36)
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, minHeight: compactList ? RoomNoteCompactCardMetrics.minimumHeight : 168, alignment: .topLeading)
        .background(AgentNotePaper(color: color, highlighted: due))
        .clipShape(RoundedRectangle(cornerRadius: 13))
        .overlay(
            RoundedRectangle(cornerRadius: 13)
                .strokeBorder(selected ? color.opacity(0.7) : due ? color.opacity(0.5) : .primary.opacity(0.1), lineWidth: selected ? 1.5 : 0.5)
        )
    }
}

private struct AgentNotePreview: View {
    let note: RoomNoteSummary
    let thumbnailCache: RoomNoteDecodedThumbnailCache?
    let thumbnail: (RoomNoteSummary) async throws -> RoomNoteImage?
    @Dependency(RoomNoteThumbnailClient.self) private var renderer
    @State private var decoded: RoomNoteNativeImage?
    @State private var decodedID: String?
    @State private var failed = false

    var body: some View {
        let image = (decodedID == note.imageID ? decoded : nil) ?? note.imageID.flatMap { thumbnailCache?.peekImage(for: $0) }
        Group {
            if let image {
                #if os(macOS)
                    Image(nsImage: image).resizable().scaledToFit()
                #else
                    Image(uiImage: image).resizable().scaledToFit()
                #endif
            } else {
                Symbols.photo.image.foregroundStyle(.secondary).accessibilityLabel(failed ? "Image preview unavailable" : "Image note")
            }
        }
        .task(id: note.imageID) {
            guard let imageID = note.imageID else {
                decoded = nil
                decodedID = nil
                failed = false
                return
            }
            if let cached = thumbnailCache?.cachedImage(for: imageID) {
                decoded = cached
                decodedID = imageID
                failed = false
                return
            }
            if thumbnailCache?.isKnownDecodeFailure(for: imageID) == true {
                decoded = nil
                decodedID = nil
                failed = true
                return
            }
            decoded = nil
            decodedID = nil
            failed = false
            do {
                if let thumbnailCache {
                    let loaded = try await thumbnailCache.image(for: note, fetch: thumbnail)
                    try Task.checkCancellation()
                    decoded = loaded
                    decodedID = loaded == nil ? nil : imageID
                    failed = loaded == nil
                } else {
                    guard let encoded = try await thumbnail(note) else {
                        try Task.checkCancellation()
                        failed = true
                        return
                    }
                    try Task.checkCancellation()
                    guard let cgImage = await renderer.decodeImage(encoded) else {
                        try Task.checkCancellation()
                        failed = true
                        return
                    }
                    try Task.checkCancellation()
                    #if os(macOS)
                        decoded = NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
                    #else
                        decoded = UIImage(cgImage: cgImage)
                    #endif
                    decodedID = imageID
                }
            } catch {
                guard !Task.isCancelled else { return }
                failed = true
            }
        }
    }
}

extension RoomNoteStatus {
    var title: String {
        switch self {
        case .active: "Active"
        case .pendingAcceptance: "Pending Acceptance"
        case .done: "Done"
        }
    }

    var symbol: Symbols {
        switch self {
        case .active: .circle
        case .pendingAcceptance: .clockCircle
        case .done: .checkmarkCircleFill
        }
    }

    var actionTitle: String {
        switch self {
        case .active: "Restore Note"
        case .pendingAcceptance: "Mark as Pending Acceptance"
        case .done: "Mark as Done"
        }
    }

    var revertActionTitle: String {
        switch self {
        case .active: "Back to Active"
        case .pendingAcceptance: "Back to Pending Acceptance"
        case .done: "Mark as Done"
        }
    }
}

private enum AgentNotePalette {
    static let colors: [Color] = [.pink, .orange, .yellow, .green, .mint, .cyan, .purple]

    static func color(at index: Int) -> Color {
        colors[index % colors.count]
    }
}

private struct AgentNotePaper: View {
    let color: Color
    var highlighted = false

    var body: some View {
        Rectangle().fill(.background).overlay(color.opacity(highlighted ? 0.22 : 0.12))
    }
}

private enum NoteShortcut { case showAgentNotes, newAgentNote, closeTab }

private extension View {
    @ViewBuilder
    func noteKeyboardShortcut(_ action: NoteShortcut) -> some View {
        #if os(macOS)
            switch action {
            case .showAgentNotes: macKeyboardShortcut(.showAgentNotes).macShortcutHelp("Show / Hide Notes", action: .showAgentNotes)
            case .newAgentNote: macKeyboardShortcut(.newAgentNote).macShortcutHelp("New Note", action: .newAgentNote)
            case .closeTab: macKeyboardShortcut(.closeTab).macShortcutHelp("Save and close", action: .closeTab)
            }
        #else
            self
        #endif
    }
}
