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

    let access: RoomNotesAccess
    let title: String
    let registerClose: (@escaping (Bool) async -> Bool) -> Void
    let registerPresentation: (@escaping @MainActor (PresentationAction) async -> Bool) -> Void
    let close: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Dependency(RoomNoteClipboardClient.self) private var clipboard
    @Dependency(\.continuousClock) private var clock
    @Dependency(\.date.now) private var now
    @State private var notes: [RoomNoteSummary] = []
    @State private var snapshotRevision: UUID?
    @State private var refreshBaseRevision: UUID?
    private struct RefreshID: Equatable {
        let revision: UUID?
        let busy: Bool
        let presented: Bool
    }

    private struct CardPageID: Hashable {
        let page: Int
        let showingDone: Bool
    }

    @State private var loading = true
    @State private var didLoad = false
    private struct ContentRequest: Identifiable {
        let id = UUID()
        let note: RoomNoteSummary
        var copy = false
    }

    @State private var contentRequest: ContentRequest?
    @State private var deleting: RoomNoteSummary?
    @State private var loadError: String?
    @State private var busy = false
    @State private var originalContent: RoomNoteContent?
    @State private var originalReminderDate: RoomNoteDate?
    @State private var draftReminderDate: RoomNoteDate?
    @State private var pendingID = UUID()
    @State private var editing: Bool
    @State private var showingDone = false
    @State private var noteID: UUID?
    @State private var draft = RoomNoteContent()
    @State private var editorID = UUID()
    @State private var selectedIndex = 0
    @State private var page = 0
    @State private var expanded = false
    @State private var closing = false
    @State private var presented = true
    @State private var cardsPerPage = 1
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
        registerClose: @escaping (@escaping (Bool) async -> Bool) -> Void = { _ in },
        registerPresentation: @escaping (@escaping @MainActor (PresentationAction) async -> Bool) -> Void = { _ in },
        close: @escaping () -> Void
    ) {
        self.access = access
        self.title = title
        self.registerClose = registerClose
        self.registerPresentation = registerPresentation
        self.close = close
        _editing = State(initialValue: newNote)
        if let cached = access.cachedCatalog(), let currentRevision = access.revision(), cached.revision == currentRevision {
            _notes = State(initialValue: cached.notes)
            _snapshotRevision = State(initialValue: cached.revision)
            _refreshBaseRevision = State(initialValue: cached.revision)
            _didLoad = State(initialValue: true)
            _loading = State(initialValue: false)
        }
    }

    private var hasContent: Bool {
        !draft.isEmpty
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

    private var visibleNotes: [RoomNoteSummary] {
        notes.filter { $0.isCompleted == showingDone }
    }

    private var doneCount: Int {
        notes.count(where: \.isCompleted)
    }

    private func nextStatus(for note: RoomNoteSummary?) -> RoomNoteStatus {
        let status = note?.status ?? .active
        return access.supportsStatus() ? status.next : status == .done ? .active : .done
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

    public var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                if showingDone, !editing {
                    Button { changeFilter(showingDone: false) } label: { Symbols.chevronLeft.image }
                        .help("Show active notes").accessibilityLabel("Show Active Notes")
                }
                HStack(spacing: 10) {
                    Symbols.noteText.image.foregroundStyle(editing ? noteColor : .secondary)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(editing ? (noteID == nil ? "New Note" : "Note") : (showingDone ? "Done Notes" : "Room Notes")).font(.headline)
                        Text(title).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                    Spacer()
                }
                .contentShape(Rectangle())
                #if os(macOS)
                    .gesture(WindowDragGesture())
                    .help("Drag to move Notes")
                #endif
                if editing {
                    Button { Task { await showList() } } label: { Symbols.rectangleStack.image }
                        .help("Show Notes").accessibilityLabel("Show Notes")
                        .noteKeyboardShortcut(.showAgentNotes)
                        .disabled(importingImages || choosingImages)
                }
                Button { Task { await beginNew() } } label: { Symbols.plus.image }
                    .help("New Note").accessibilityLabel("New Note")
                    .noteKeyboardShortcut(.newAgentNote)
                    .disabled(!didLoad || importingImages || choosingImages)
                Button { Task { _ = await finish(animated: true) } } label: { Symbols.xmark.image }
                    .help("Save and close (Esc)").accessibilityLabel("Close Notes")
                    .noteKeyboardShortcut(.closeTab)
                    .disabled(importingImages || choosingImages)
            }
            .buttonStyle(.borderless)
            .padding(20)
            if let issue = error ?? copyError ?? loadError {
                VStack(spacing: 8) {
                    Text(issue).font(.callout).foregroundStyle(.red).textSelection(.enabled)
                    Button("Refresh Notes") { Task { await reload(force: true) } }
                    if editing, hasContent, error != nil {
                        Button("Save as New Note") {
                            noteID = nil
                            originalContent = nil
                            originalReminderDate = nil
                            pendingID = UUID()
                            Task { _ = await finish(animated: true) }
                        }
                    }
                }
                .padding(.horizontal, 20).padding(.bottom, 10)
            }
            if editing {
                editor
            } else if loading {
                ProgressView("Loading Room notes…").frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if !didLoad {
                ContentUnavailableView("Notes unavailable", symbol: .exclamationmarkTriangle, description: "Connect to an updated Host to load this Room's notes.")
            } else {
                cards.disabled(contentRequest != nil)
            }
        }
        .background {
            RoundedRectangle(cornerRadius: 22).fill(.regularMaterial)
                .overlay {
                    if editing, !loading {
                        RoundedRectangle(cornerRadius: 22).fill(noteColor.opacity(0.08))
                    }
                }
        }
        .overlay(RoundedRectangle(cornerRadius: 22).strokeBorder(.primary.opacity(0.1)))
        .overlay {
            if contentRequest != nil {
                VStack(spacing: 12) {
                    ProgressView("Opening note…")
                    Button("Cancel") { contentRequest = nil }
                }
                .padding(24).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
            }
        }
        .alert(item: $deleting) { note in
            Alert(title: Text("Delete Note?"), message: Text("This permanently deletes the note and its images from this Room on all devices."), primaryButton: .destructive(Text("Delete")) {
                Task { await deleteNote(note) }
            }, secondaryButton: .cancel())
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
        .opacity(closing ? 0 : 1)
        .scaleEffect(closing && !reduceMotion ? 0.96 : 1, anchor: .bottom)
        .disabled(busy || closing)
        #if os(macOS)
            .interactiveDismissDisabled(editing && hasContent || busy || importingImages || choosingImages)
            .onExitCommand { Task { _ = await finish(animated: true) } }
            .background {
                if editing {
                    Button("Save Note") { Task { await saveInPlace() } }
                        .keyboardShortcut("s", modifiers: .command)
                        .hidden().accessibilityHidden(true)
                } else {
                    Button("Copy Note", action: copySelectedNote)
                        .keyboardShortcut("c", modifiers: .command)
                        .disabled(visibleNotes.isEmpty || contentRequest != nil)
                        .hidden().accessibilityHidden(true)
                    Button("Hide Notes") { Task { _ = await finish(animated: true) } }
                        .noteKeyboardShortcut(.showAgentNotes)
                        .hidden().accessibilityHidden(true)
                }
            }
        #else
            .background {
                RoomNotesSheetDismissal(saveBeforeDismiss: editing && hasContent || busy || importingImages || choosingImages) {
                    Task { _ = await finish(animated: false) }
                }
                .frame(width: 0, height: 0)
            }
        #endif
            .onAppear {
                registerClose { animated in await finish(animated: animated) }
                registerPresentation { action in
                    if case .toggleList = action, !editing {
                        _ = await finish(animated: true)
                        return false
                    }
                    closing = false
                    presented = true
                    switch action {
                    case .newNote: await beginNew()
                    case .showList,
                         .toggleList: await showList()
                    }
                    return true
                }
            }
            .task(id: RefreshID(revision: access.revision(), busy: busy, presented: presented)) {
                guard !busy, presented else { return }
                await reload()
            }
            .task(id: contentRequest?.id) {
                guard let request = contentRequest else { return }
                do {
                    let note = try await access.content(request.note)
                    try Task.checkCancellation()
                    guard contentRequest?.id == request.id, !closing else { return }
                    if request.copy {
                        copy(note.content)
                    } else {
                        openContent(note)
                    }
                    contentRequest = nil
                } catch {
                    guard !Task.isCancelled, contentRequest?.id == request.id else { return }
                    self.error = error.localizedDescription
                    contentRequest = nil
                }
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
                    guard imageImport?.id == request.id, request.editorID == editorID, editing, !closing else { return }
                    guard access.supportsImages() else { throw RoomNotesWire.Failure("Update the Host Mac to use images in Room notes.") }
                    guard draft == originalDraft else { throw RoomNotesWire.Failure("The note changed while adding images. Its draft has been kept; select the images again.") }
                    draft = content
                    error = nil
                } catch is CancellationError {
                } catch {
                    guard imageImport?.id == request.id, request.editorID == editorID else { return }
                    self.error = error.localizedDescription
                }
            }
            .task(id: closing) {
                guard closing else { return }
                do { try await Task.sleep(for: .milliseconds(reduceMotion ? 70 : 200)) }
                catch { return }
                presented = false
                close()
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
                page = selectedIndex / cardsPerPage
            }
    }

    private var editor: some View {
        VStack(spacing: 14) {
            VStack(alignment: .leading, spacing: 8) {
                RoundedRectangle(cornerRadius: 2).fill(noteColor.opacity(0.65))
                    .frame(width: 32, height: 4).padding(.horizontal, 14).padding(.top, 14)
                AgentNoteTextEditor(content: $draft, selectAll: noteID != nil, supportsImages: access.supportsImages(), onError: { error = $0 }, onEscape: { Task { _ = await finish(animated: true) } })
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
            .clipShape(RoundedRectangle(cornerRadius: 13))
            .overlay(RoundedRectangle(cornerRadius: 13).strokeBorder(noteColor.opacity(0.3), lineWidth: 0.5).allowsHitTesting(false))
            RoomNoteReminderControl(date: $draftReminderDate, supported: access.supportsDates(), now: { now })
                .disabled(!didLoad || loading || importingImages || choosingImages)
            if importingImages {
                HStack {
                    ProgressView("Adding images…")
                    Spacer()
                    Button("Cancel") { imageImport = nil }
                        .accessibilityIdentifier("agent-note-image-cancel")
                }
            }
            HStack(spacing: 6) {
                let note = notes.first(where: { $0.id == noteID })
                Menu {
                    Button("Photo Library…") { chooseImages(photos: true) }
                    Button("Choose image files…") { chooseImages(photos: false) }
                } label: {
                    Label("Add images", symbol: .photoBadgePlus).labelStyle(.iconOnly)
                        .frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .help(access.supportsImages() ? "Add Images" : "Update the Host Mac to use images in Room notes.")
                .accessibilityLabel("Add Images")
                .accessibilityIdentifier("agent-note-add-images")
                .disabled(!access.supportsImages() || !didLoad || loading || importingImages || choosingImages)
                statusButton(note)
                Button { copyFeedbackID = copy(draft) ? UUID() : nil } label: {
                    Label("Copy", symbol: copyFeedbackID == nil ? .docOnDoc : .checkmark).labelStyle(.iconOnly)
                        .frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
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
                Button(role: .destructive) { deleting = note } label: {
                    Symbols.trash.image.frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .help("Delete Note").accessibilityLabel("Delete Note")
                .accessibilityIdentifier("agent-note-editor-delete")
                .disabled(note == nil || importingImages)
                Spacer()
                #if os(macOS)
                    Text("Esc saves and closes").font(.caption).foregroundStyle(.secondary)
                #endif
                Button { Task { _ = await finish(animated: true) } } label: {
                    Label("Save & Close", symbol: .trayAndArrowDown).labelStyle(.iconOnly)
                        .frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
                }
                .keyboardShortcut(.return, modifiers: .command).buttonStyle(.borderless)
                .help("Save & Close").accessibilityLabel("Save & Close")
                .accessibilityIdentifier("agent-note-editor-save")
                .disabled(!hasContent || loading || importingImages || choosingImages)
            }
        }
        .padding(.horizontal, 20).padding(.bottom, 20)
    }

    private func statusButton(_ note: RoomNoteSummary?) -> some View {
        let unavailable = noteID != nil && note == nil
        let status = note?.status ?? .active
        let title = unavailable ? "Unavailable" : status.title
        let hint = unavailable ? "This note is no longer available. You can still copy your draft." : nextStatus(for: note).actionTitle
        return Button { Task { await advanceStatus(note) } } label: { Label(title, symbol: unavailable ? .exclamationmarkTriangle : status.symbol) }
            .buttonStyle(.bordered).tint(.secondary)
            .disabled(unavailable || !canChangeStatus || !hasContent || loading || importingImages || choosingImages)
            .help(hint)
            .accessibilityLabel("Note Status")
            .accessibilityValue(title)
            .accessibilityHint(hint)
            .accessibilityIdentifier("agent-note-editor-done")
    }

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
        guard !sources.isEmpty, imagePickerEditorID == editorID, editing, presented, !closing, !importingImages else { return }
        guard access.supportsImages() else {
            error = "Update the Host Mac to use images in Room notes."
            return
        }
        error = nil
        imageImport = .init(editorID: editorID, sources: sources)
    }

    private var cards: some View {
        GeometryReader { geometry in
            let pageSize = max(1, min(7, Int((geometry.size.width - 80) / 100)))
            let pageCount = max(1, (visibleNotes.count + pageSize - 1) / pageSize)
            let currentPage = min(page, pageCount - 1)
            let start = currentPage * pageSize
            let visible = Array(visibleNotes.dropFirst(start).prefix(pageSize))
            VStack(spacing: 0) {
                GeometryReader { fan in
                    ZStack {
                        if visibleNotes.isEmpty {
                            VStack(spacing: 14) {
                                (showingDone ? Symbols.checkmarkCircle : Symbols.noteText).image.font(.system(size: 38, weight: .light)).foregroundStyle(.secondary)
                                Text(showingDone ? "No done notes yet" : "No active notes for this Room").font(.headline)
                                Text(showingDone ? "Completed notes stay here until you restore them." : "Paste text or an image to keep with this Room.").foregroundStyle(.secondary)
                                if !showingDone {
                                    Button("New Note") { Task { await beginNew() } }.buttonStyle(.borderedProminent)
                                }
                            }
                            .padding(20)
                        }
                        ForEach(Array(visible.enumerated()), id: \.element.id) { index, note in
                            let position = AgentNoteFanPosition(index: index, count: visible.count, width: geometry.size.width)
                            let positioned = (expanded && !closing) || reduceMotion
                            Button { open(note) } label: {
                                AgentNoteCard(note: note, colorIndex: notes.firstIndex(where: { $0.id == note.id }) ?? 0, selected: selectedIndex == start + index, thumbnail: access.thumbnail)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Note \(start + index + 1): \(String(note.preview.prefix(100)))")
                            .accessibilityHint("Open and select all text")
                            .accessibilityValue(noteAccessibilityValue(note, selected: selectedIndex == start + index))
                            .accessibilityIdentifier("agent-note-open-\(note.id)")
                            .overlay(alignment: .bottomTrailing) {
                                Button { Task { await advanceStatus(note) } } label: {
                                    note.status.symbol.image
                                        .font(.system(size: 25, weight: .medium))
                                        .foregroundStyle(.secondary)
                                        .background(.background.opacity(0.85), in: Circle())
                                        .frame(width: AgentNoteFanPosition.statusButtonSize, height: AgentNoteFanPosition.statusButtonSize)
                                        .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .disabled(!canChangeStatus)
                                .help(canChangeStatus ? nextStatus(for: note).actionTitle : "Update the Host Mac to change Room note status.")
                                .accessibilityLabel("Note Status")
                                .accessibilityValue(note.status.title)
                                .accessibilityHint(nextStatus(for: note).actionTitle)
                                .accessibilityIdentifier("agent-note-done-\(note.id)")
                                .padding(AgentNoteFanPosition.statusButtonInset)
                            }
                            .rotationEffect(.degrees(positioned ? position.angle : 0), anchor: .bottom)
                            .scaleEffect(positioned ? 1 : 0.15, anchor: .bottom)
                            .offset(
                                x: positioned ? position.x : 0,
                                y: positioned ? position.y : 220
                            )
                            .opacity(expanded && !closing ? 1 : 0)
                            .zIndex(selectedIndex == start + index ? 100 : Double(index))
                            .animation(reduceMotion ? .easeOut(duration: 0.12) : .spring(duration: 0.4, bounce: 0.18).delay(Double(index) * 0.018), value: expanded && !closing)
                            .contextMenu {
                                Button("Open") { open(note) }
                                Button("Copy") { contentRequest = .init(note: note, copy: true) }
                                Divider()
                                Button(nextStatus(for: note).actionTitle) { Task { await advanceStatus(note) } }
                                    .disabled(!canChangeStatus)
                                Button("Delete", role: .destructive) { deleting = note }
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    #if os(iOS)
                        .contentShape(Rectangle())
                        .gesture(RoomNoteCardSwipe(isEnabled: !busy && !closing && contentRequest == nil && visibleNotes.count > 1) { delta in
                            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.15)) {
                                moveSelection(delta, pageSize: pageSize)
                            }
                        })
                    #endif
                        .onContinuousHover { phase in
                            if
                                case let .active(location) = phase,
                                let index = AgentNoteFanPosition.index(at: location, count: visible.count, size: fan.size),
                                selectedIndex != start + index {
                                selectedIndex = start + index
                            }
                        }
                }
                HStack {
                    Text(showingDone ? "\(visibleNotes.count) done notes" : "\(visibleNotes.count) notes · Select a card to copy or edit")
                        .font(.caption).foregroundStyle(.secondary).lineLimit(2)
                    Spacer()
                    if pageCount > 1 {
                        Button { page = max(0, currentPage - 1)
                            selectedIndex = page * pageSize
                        } label: { Symbols.chevronLeft.image }
                            .disabled(currentPage == 0).accessibilityLabel("Previous Notes")
                        Text("\(currentPage + 1) / \(pageCount)").font(.caption.monospacedDigit())
                        Button { page = min(pageCount - 1, currentPage + 1)
                            selectedIndex = page * pageSize
                        } label: { Symbols.chevronRight.image }
                            .disabled(currentPage == pageCount - 1).accessibilityLabel("Next Notes")
                    }
                    Button { changeFilter(showingDone: !showingDone) } label: {
                        Symbols.trash.image
                            .font(.system(size: 28, weight: .regular))
                            .symbolRenderingMode(.hierarchical)
                            .foregroundStyle(showingDone ? .primary : .secondary)
                            .frame(width: 44, height: 44)
                            .background(showingDone ? Color.primary.opacity(0.08) : .clear, in: RoundedRectangle(cornerRadius: 10))
                            .overlay(alignment: .topTrailing) {
                                Text("\(doneCount)").font(.caption2.bold().monospacedDigit())
                                    .foregroundStyle(.white).padding(.horizontal, 5)
                                    .frame(minWidth: 18, minHeight: 18)
                                    .background(.tint, in: Capsule())
                                    .accessibilityHidden(true)
                            }
                    }
                    .buttonStyle(.plain)
                    .help(showingDone ? "Show active notes" : "View done notes")
                    .accessibilityLabel("Done Notes")
                    .accessibilityValue("\(doneCount) done notes")
                    .accessibilityIdentifier("agent-notes-done-list")
                }
                .padding(20)
            }
            .focusable().focused($listFocused).focusEffectDisabled()
            .onKeyPress(.leftArrow) { moveSelection(-1, pageSize: pageSize)
                return .handled
            }
            .onKeyPress(.rightArrow) { moveSelection(1, pageSize: pageSize)
                return .handled
            }
            .onKeyPress(.return) {
                guard !visibleNotes.isEmpty else { return .ignored }
                open(visibleNotes[min(selectedIndex, visibleNotes.count - 1)])
                return .handled
            }
            .onChange(of: pageSize, initial: true) { _, size in
                cardsPerPage = size
                page = selectedIndex / size
            }
            .task(id: CardPageID(page: currentPage, showingDone: showingDone)) {
                expanded = false
                await Task.yield()
                guard !Task.isCancelled else { return }
                expanded = true
                listFocused = true
            }
        }
    }

    private func noteAccessibilityValue(_ note: RoomNoteSummary, selected: Bool) -> String {
        var value = note.status.title
        if let date = note.reminderDate {
            value += ", Reminder date: \(date.description)"
        }
        if selected {
            value += ", Selected"
        }
        return value
    }

    private func reload(force: Bool = false) async {
        if
            !force, didLoad, snapshotRevision != nil, error == nil, loadError == nil,
            access.revision() == snapshotRevision || access.revision() == refreshBaseRevision {
            return
        }
        if force || error != nil || loadError != nil {
            access.invalidateCatalog()
            if force, !didLoad {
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
        } catch {
            guard !Task.isCancelled else { return }
            loadError = error.localizedDescription
        }
        loading = false
    }

    private func moveSelection(_ delta: Int, pageSize: Int) {
        guard let selection = RoomNoteCardNavigation.move(from: selectedIndex, by: delta, count: visibleNotes.count, pageSize: pageSize) else { return }
        selectedIndex = selection.index
        page = selection.page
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
        guard !editing, !visibleNotes.isEmpty, !busy, !closing, contentRequest == nil else { return }
        contentRequest = .init(note: visibleNotes[min(selectedIndex, visibleNotes.count - 1)], copy: true)
    }

    private func changeFilter(showingDone: Bool) {
        self.showingDone = showingDone
        selectedIndex = 0
        page = 0
    }

    private func updateNotes(_ operation: ManageRoomNotes.Operation) async throws {
        let observedRevision = access.revision()
        let loaded = try await access.load(operation)
        try Task.checkCancellation()
        let selectedID = !editing && visibleNotes.indices.contains(selectedIndex) ? visibleNotes[selectedIndex].id : nil
        notes = loaded.notes
        if let selectedID, let index = visibleNotes.firstIndex(where: { $0.id == selectedID }) {
            selectedIndex = index
        } else {
            selectedIndex = min(selectedIndex, max(0, visibleNotes.count - 1))
        }
        page = selectedIndex / cardsPerPage
        snapshotRevision = loaded.revision
        refreshBaseRevision = observedRevision
    }

    private func saveDraft() async -> Bool {
        guard !importingImages, !choosingImages else { return false }
        guard access.isAvailable() else { close()
            return false
        }
        guard editing, hasContent else { return true }
        let dateChanged = draftReminderDate != originalReminderDate
        guard draft != originalContent || dateChanged else { return true }
        do {
            let id = noteID ?? pendingID
            let content = draft
            let reminderDate = draftReminderDate
            guard !dateChanged || access.supportsDates() else { throw RoomNotesWire.Failure("Update the Host Mac to set Room note reminder dates.") }
            if content != originalContent {
                let operation: ManageRoomNotes.Operation
                if content.images.isEmpty, originalContent?.images.isEmpty != false {
                    operation = .save(id: id, text: content.plainText, expectedText: originalContent?.plainText)
                } else {
                    guard access.supportsImages() else { throw RoomNotesWire.Failure("Update the Host Mac to use images in Room notes.") }
                    operation = .saveContent(id: id, content: content, expectedContent: originalContent)
                }
                try await updateNotes(operation)
                noteID = id
                originalContent = content
            }
            if dateChanged {
                try await updateNotes(.setReminderDate(id: id, date: reminderDate, expectedDate: originalReminderDate))
                originalReminderDate = reminderDate
            }
            let dateUnchanged = draftReminderDate == reminderDate
            if !dateChanged, dateUnchanged {
                originalReminderDate = notes.first(where: { $0.id == id })?.reminderDate
                draftReminderDate = originalReminderDate
            }
            error = nil
            return draft == content && dateUnchanged
        } catch { self.error = error.localizedDescription
            return false
        }
    }

    private func finish(animated: Bool) async -> Bool {
        guard !busy else { return false }
        contentRequest = nil
        busy = true
        defer { busy = false }
        if closing {
            if !animated {
                close()
            }
            return true
        }
        guard await saveDraft() else { return false }
        if animated {
            withAnimation(.easeOut(duration: 0.18)) { closing = true }
        } else {
            presented = false
            close()
        }
        return true
    }

    private func saveInPlace() async {
        guard !busy, !closing else { return }
        busy = true
        defer { busy = false }
        _ = await saveDraft()
    }

    private func beginNew() async {
        guard !busy else { return }
        contentRequest = nil
        busy = true
        defer { busy = false }
        guard await saveDraft() else { return }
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

    private func showList() async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        guard await saveDraft() else { return }
        if editing, let note = notes.first(where: { $0.id == noteID }) {
            showingDone = note.isCompleted
            selectedIndex = visibleNotes.firstIndex(where: { $0.id == note.id }) ?? 0
            page = selectedIndex / cardsPerPage
        }
        editing = false
        listFocused = true
    }

    private func open(_ note: RoomNoteSummary) {
        contentRequest = .init(note: note)
    }

    private func openContent(_ note: RoomNote) {
        originalContent = note.content
        originalReminderDate = note.reminderDate
        draftReminderDate = note.reminderDate
        noteID = note.id
        draft = note.content
        editorID = UUID()
        editing = true
    }

    private func deleteNote(_ note: RoomNoteSummary) async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        do {
            try await updateNotes(.delete(id: note.id))
            if noteID == note.id {
                noteID = nil
                originalContent = nil
                originalReminderDate = nil
                draftReminderDate = nil
                draft = .init()
                pendingID = UUID()
                editing = false
            }
            error = nil
        } catch { self.error = error.localizedDescription }
    }

    private func advanceStatus(_ selectedNote: RoomNoteSummary?) async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        if editing {
            guard await saveDraft() else { return }
        }
        guard let note = selectedNote ?? notes.first(where: { $0.id == noteID }) else { return }
        do {
            let operation: ManageRoomNotes.Operation = access.supportsStatus()
                ? .setStatus(id: note.id, status: nextStatus(for: note))
                : .setCompleted(id: note.id, completed: !note.isCompleted)
            try await updateNotes(operation)
            noteID = nil
            originalContent = nil
            originalReminderDate = nil
            draftReminderDate = nil
            pendingID = UUID()
            draft = RoomNoteContent()
            editing = false
            error = nil
        } catch { self.error = error.localizedDescription }
    }
}

struct AgentNoteCard: View {
    let note: RoomNoteSummary
    let colorIndex: Int
    var selected = false
    let thumbnail: (RoomNoteSummary) async throws -> RoomNoteImage?

    @Environment(\.calendar) private var calendar
    @Environment(\.timeZone) private var timeZone

    var body: some View {
        TimelineView(.periodic(from: .now, by: 60)) { context in
            card(at: context.date)
        }
    }

    private func card(at now: Date) -> some View {
        var calendar = calendar
        calendar.timeZone = timeZone
        let due = note.isReminderDue(at: now, calendar: calendar)
        let color: Color = due ? .red : note.status == .pendingAcceptance ? .gray : AgentNotePalette.color(at: colorIndex)
        return VStack(alignment: .leading, spacing: 14) {
            HStack {
                RoundedRectangle(cornerRadius: 2).fill(color.opacity(0.65)).frame(width: 32, height: 4)
                Spacer()
                if note.status == .pendingAcceptance {
                    Text(note.status.title).font(.caption2).foregroundStyle(.secondary).lineLimit(1).minimumScaleFactor(0.75)
                }
            }
            if note.imageID != nil {
                AgentNotePreview(note: note, thumbnail: thumbnail).frame(maxWidth: .infinity, maxHeight: 90)
            }
            Text(note.preview).font(.system(size: 14)).foregroundStyle(.primary)
                .strikethrough(note.isCompleted)
                .lineLimit(note.imageID == nil ? 9 : 4).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            if let date = note.reminderDate {
                HStack(spacing: 5) {
                    Label(date.description, symbol: .calendar)
                    if due {
                        Text("Due").fontWeight(.semibold)
                    }
                }
                .font(.caption2).foregroundStyle(due ? Color.primary : .secondary)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Reminder date: \(date.description)\(due ? ", Due" : "")")
                .accessibilityIdentifier("agent-note-card-reminder")
            }
            Text(note.updatedAt, style: .date).font(.caption2).foregroundStyle(.secondary)
                .padding(.trailing, 34)
        }
        .padding(18)
        .frame(width: AgentNoteFanPosition.cardSize.width, height: AgentNoteFanPosition.cardSize.height)
        .background(AgentNotePaper(color: color, highlighted: due))
        .clipShape(RoundedRectangle(cornerRadius: 13))
        .overlay(RoundedRectangle(cornerRadius: 13).strokeBorder(selected ? color.opacity(0.7) : due ? color.opacity(0.5) : .primary.opacity(0.1), lineWidth: selected ? 1.5 : 0.5))
        .shadow(color: .black.opacity(selected ? 0.2 : 0.1), radius: selected ? 16 : 8, x: 0, y: 6)
    }
}

private struct AgentNotePreview: View {
    let note: RoomNoteSummary
    let thumbnail: (RoomNoteSummary) async throws -> RoomNoteImage?
    @State private var image: RoomNoteImage?
    @State private var failed = false

    var body: some View {
        Group {
            if let image {
                RoomNoteThumbnail(image: image)
            } else {
                Symbols.photo.image.foregroundStyle(.secondary).accessibilityLabel(failed ? "Image preview unavailable" : "Image note")
            }
        }
        .task(id: note.imageID) {
            image = nil
            failed = false
            do {
                let preview = try await thumbnail(note)
                try Task.checkCancellation()
                image = preview
            } catch {
                guard !Task.isCancelled else { return }
                failed = true
            }
        }
    }
}

private extension RoomNoteStatus {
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
