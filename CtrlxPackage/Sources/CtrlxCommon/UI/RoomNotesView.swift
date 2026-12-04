#if os(macOS)
    import AppKit
#else
    import UIKit
#endif
import CtrlxNetworking
import Dependencies
import SwiftUI

@MainActor
public struct RoomNotesView: View {
    let access: RoomNotesAccess
    let title: String
    let registerClose: (@escaping (Bool) async -> Bool) -> Void
    let close: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Dependency(ClipboardClient.self) private var clipboard
    @State private var notes: [RoomNote] = []
    private struct RefreshID: Equatable {
        let revision: UUID?
        let busy: Bool
    }

    @State private var loading = true
    @State private var didLoad = false
    @State private var loadError: String?
    @State private var busy = false
    @State private var originalText: String?
    @State private var pendingID = UUID()
    @State private var editing: Bool
    @State private var noteID: UUID?
    @State private var draft = ""
    @State private var editorID = UUID()
    @State private var selectedIndex = 0
    @State private var page = 0
    @State private var expanded = false
    @State private var closing = false
    @State private var error: String?
    @FocusState private var listFocused: Bool

    public init(
        access: RoomNotesAccess,
        title: String,
        newNote: Bool,
        registerClose: @escaping (@escaping (Bool) async -> Bool) -> Void = { _ in },
        close: @escaping () -> Void
    ) {
        self.access = access
        self.title = title
        self.registerClose = registerClose
        self.close = close
        _editing = State(initialValue: newNote)
    }

    private var hasText: Bool {
        !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var noteColor: Color {
        AgentNotePalette.color(at: noteID.flatMap { id in notes.firstIndex { $0.id == id } } ?? 0)
    }

    public var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Symbols.noteText.image.foregroundStyle(editing ? noteColor : .secondary)
                VStack(alignment: .leading, spacing: 2) {
                    Text(editing ? (noteID == nil ? "New Note" : "Note") : "Room Notes").font(.headline)
                    Text(title).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer()
                if editing {
                    Button { Task { await showList() } } label: { Symbols.rectangleStack.image }
                        .help("Show Notes").accessibilityLabel("Show Notes")
                        .noteKeyboardShortcut(.showAgentNotes)
                }
                Button { Task { await beginNew() } } label: { Symbols.plus.image }
                    .help("New Note").accessibilityLabel("New Note")
                    .noteKeyboardShortcut(.newAgentNote)
                    .disabled(!didLoad)
                Button { Task { _ = await finish(animated: true) } } label: { Symbols.xmark.image }
                    .help("Save and close (Esc)").accessibilityLabel("Close Notes")
                    .noteKeyboardShortcut(.closeTab)
            }
            .buttonStyle(.borderless)
            .padding(20)
            if let issue = error ?? loadError {
                VStack(spacing: 8) {
                    Text(issue).font(.callout).foregroundStyle(.red).textSelection(.enabled)
                    Button("Refresh Notes") { Task { await reload() } }
                    if editing, hasText, error != nil {
                        Button("Save as New Note") {
                            noteID = nil
                            originalText = nil
                            pendingID = UUID()
                            Task { _ = await finish(animated: true) }
                        }
                    }
                }
                .padding(.horizontal, 20).padding(.bottom, 10)
            }
            if loading {
                ProgressView("Loading Room notes…").frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if !didLoad {
                ContentUnavailableView("Notes unavailable", symbol: .exclamationmarkTriangle, description: "Connect to an updated Host to load this Room's notes.")
            } else if editing {
                editor
            } else if notes.isEmpty {
                VStack(spacing: 14) {
                    Symbols.noteText.image.font(.system(size: 38, weight: .light)).foregroundStyle(.secondary)
                    Text("No notes for this Room yet").font(.headline)
                    Text("Paste a thought, a command, or a piece of text.").foregroundStyle(.secondary)
                    Button("New Note") { Task { await beginNew() } }.buttonStyle(.borderedProminent)
                        .disabled(!didLoad)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                cards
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
        .opacity(closing ? 0 : 1)
        .scaleEffect(closing && !reduceMotion ? 0.96 : 1, anchor: .bottom)
        .disabled(busy || closing)
        .interactiveDismissDisabled(editing && hasText || busy)
        #if os(macOS)
            .onExitCommand { Task { _ = await finish(animated: true) } }
        #endif
            .onAppear { registerClose { animated in await finish(animated: animated) } }
            .task(id: RefreshID(revision: access.revision(), busy: busy)) {
                guard !busy else { return }
                await reload()
            }
            .task(id: closing) {
                guard closing else { return }
                do { try await Task.sleep(for: .milliseconds(reduceMotion ? 70 : 200)) }
                catch { return }
                close()
            }
            .onChange(of: notes.count) { _, count in selectedIndex = min(selectedIndex, max(0, count - 1)) }
    }

    private var editor: some View {
        VStack(spacing: 14) {
            VStack(alignment: .leading, spacing: 8) {
                RoundedRectangle(cornerRadius: 2).fill(noteColor.opacity(0.65))
                    .frame(width: 32, height: 4).padding(.horizontal, 14).padding(.top, 14)
                AgentNoteTextEditor(text: $draft, selectAll: noteID != nil, onEscape: { Task { _ = await finish(animated: true) } })
                    .id(editorID)
                    .overlay(alignment: .topLeading) {
                        if draft.isEmpty {
                            Text("Paste or type a note…").foregroundStyle(.tertiary).padding(14).allowsHitTesting(false)
                        }
                    }
                    .accessibilityIdentifier("agent-note-editor")
            }
            .background(AgentNotePaper(color: noteColor))
            .clipShape(RoundedRectangle(cornerRadius: 13))
            .overlay(RoundedRectangle(cornerRadius: 13).strokeBorder(noteColor.opacity(0.3), lineWidth: 0.5).allowsHitTesting(false))
            HStack {
                if let noteID {
                    Button(role: .destructive) { Task { await delete(noteID) } } label: { Label("Delete", symbol: .trash) }
                    Button { clipboard.setString(draft) } label: { Label("Copy", symbol: .docOnDoc) }.disabled(!hasText)
                }
                Spacer()
                #if os(macOS)
                    Text("Esc saves and closes").font(.caption).foregroundStyle(.secondary)
                #endif
                Button("Save & Close") { Task { _ = await finish(animated: true) } }
                    .keyboardShortcut(.return, modifiers: .command).buttonStyle(.borderedProminent)
                    .disabled(!hasText || loading)
            }
        }
        .padding(.horizontal, 20).padding(.bottom, 20)
    }

    private var cards: some View {
        GeometryReader { geometry in
            let pageSize = max(1, min(7, Int((geometry.size.width - 80) / 100)))
            let pageCount = max(1, (notes.count + pageSize - 1) / pageSize)
            let currentPage = min(page, pageCount - 1)
            let start = currentPage * pageSize
            let visible = Array(notes.dropFirst(start).prefix(pageSize))
            VStack(spacing: 0) {
                ZStack {
                    ForEach(Array(visible.enumerated()), id: \.element.id) { index, note in
                        let position = AgentNoteFanPosition(index: index, count: visible.count, width: geometry.size.width)
                        let positioned = (expanded && !closing) || reduceMotion
                        Button { open(note) } label: {
                            AgentNoteCard(note: note, colorIndex: start + index, selected: selectedIndex == start + index)
                        }
                        .buttonStyle(.plain)
                        .rotationEffect(.degrees(positioned ? position.angle : 0), anchor: .bottom)
                        .scaleEffect(positioned ? 1 : 0.15, anchor: .bottom)
                        .offset(
                            x: positioned ? position.x : 0,
                            y: positioned ? position.y : 220
                        )
                        .opacity(expanded && !closing ? 1 : 0)
                        .zIndex(selectedIndex == start + index ? 100 : Double(index))
                        .animation(reduceMotion ? .easeOut(duration: 0.12) : .spring(duration: 0.4, bounce: 0.18).delay(Double(index) * 0.018), value: expanded && !closing)
                        .onHover {
                            if $0 {
                                selectedIndex = start + index
                            }
                        }
                        .contextMenu {
                            Button("Open") { open(note) }
                            Button("Copy") { clipboard.setString(note.text) }
                            Divider()
                            Button("Delete", role: .destructive) { Task { await delete(note.id) } }
                        }
                        .accessibilityLabel("Note \(start + index + 1): \(String(note.text.prefix(100)))")
                        .accessibilityHint("Open and select all text")
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                HStack {
                    Text("\(notes.count) notes · Select a card to copy or edit")
                        .font(.caption).foregroundStyle(.secondary)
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
                guard !notes.isEmpty else { return .ignored }
                open(notes[min(selectedIndex, notes.count - 1)])
                return .handled
            }
            .task(id: currentPage) {
                expanded = false
                await Task.yield()
                guard !Task.isCancelled else { return }
                expanded = true
                listFocused = true
            }
        }
    }

    private func reload() async {
        do {
            let loaded = try await access.perform(.list)
            guard !Task.isCancelled else { return }
            notes = loaded
            didLoad = true
            loadError = nil
        } catch {
            guard !Task.isCancelled else { return }
            loadError = error.localizedDescription
        }
        loading = false
    }

    private func moveSelection(_ delta: Int, pageSize: Int) {
        guard !notes.isEmpty else { return }
        selectedIndex = min(max(0, selectedIndex + delta), notes.count - 1)
        page = selectedIndex / pageSize
    }

    private func saveDraft() async -> Bool {
        guard access.isAvailable() else { close()
            return false
        }
        guard editing, hasText, draft != originalText else { return true }
        do {
            let id = noteID ?? pendingID
            let text = draft
            notes = try await access.perform(.save(id: id, text: text, expectedText: originalText))
            noteID = id
            originalText = text
            error = nil
            return draft == text
        } catch { self.error = error.localizedDescription
            return false
        }
    }

    private func finish(animated: Bool) async -> Bool {
        guard !busy else { return false }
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
            close()
        }
        return true
    }

    private func beginNew() async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        guard await saveDraft() else { return }
        noteID = nil
        originalText = nil
        pendingID = UUID()
        draft = ""
        editing = true
        editorID = UUID()
    }

    private func showList() async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        guard await saveDraft() else { return }
        editing = false
        expanded = false
        page = 0
        selectedIndex = 0
    }

    private func open(_ note: RoomNote) {
        originalText = note.text
        noteID = note.id
        draft = note.text
        editorID = UUID()
        editing = true
    }

    private func delete(_ id: UUID) async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        do {
            notes = try await access.perform(.delete(id: id))
            noteID = nil
            originalText = nil
            pendingID = UUID()
            draft = ""
            editing = false
            error = nil
        } catch { self.error = error.localizedDescription }
    }
}

struct AgentNoteCard: View {
    let note: RoomNote
    let colorIndex: Int
    var selected = false

    private var color: Color {
        AgentNotePalette.color(at: colorIndex)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            RoundedRectangle(cornerRadius: 2).fill(color.opacity(0.65)).frame(width: 32, height: 4)
            Text(note.preview).font(.system(size: 14)).foregroundStyle(.primary)
                .lineLimit(9).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            Text(note.updatedAt, style: .date).font(.caption2).foregroundStyle(.secondary)
        }
        .padding(18)
        .frame(width: 184, height: 244)
        .background(AgentNotePaper(color: color))
        .clipShape(RoundedRectangle(cornerRadius: 13))
        .overlay(RoundedRectangle(cornerRadius: 13).strokeBorder(selected ? color.opacity(0.7) : .primary.opacity(0.1), lineWidth: selected ? 1.5 : 0.5))
        .shadow(color: .black.opacity(selected ? 0.2 : 0.1), radius: selected ? 16 : 8, x: 0, y: 6)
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

    var body: some View {
        Rectangle().fill(.background).overlay(color.opacity(0.12))
    }
}

#if os(macOS)
    struct AgentNoteTextEditor: NSViewRepresentable {
        @Environment(\.isEnabled) private var isEnabled
        @Binding var text: String
        let selectAll: Bool
        let onEscape: () -> Void

        func makeNSView(context: Context) -> NSScrollView {
            let scroll = NSScrollView()
            scroll.drawsBackground = false
            scroll.hasVerticalScroller = true
            scroll.autohidesScrollers = true
            let editor = AgentNoteNativeTextView()
            editor.isRichText = false
            editor.frame = .init(x: 0, y: 0, width: 640, height: 330)
            editor.minSize = .init(width: 0, height: 280)
            editor.maxSize = .init(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
            editor.allowsUndo = true
            editor.drawsBackground = false
            editor.font = .systemFont(ofSize: 15)
            editor.textColor = .labelColor
            editor.insertionPointColor = .controlAccentColor
            editor.textContainerInset = .init(width: 10, height: 12)
            editor.isVerticallyResizable = true
            editor.isHorizontallyResizable = false
            editor.autoresizingMask = [.width]
            editor.textContainer?.widthTracksTextView = true
            editor.textContainer?.containerSize = .init(width: 0, height: CGFloat.greatestFiniteMagnitude)
            editor.isAutomaticQuoteSubstitutionEnabled = false
            editor.isAutomaticDashSubstitutionEnabled = false
            editor.string = text
            editor.selectOnFocus = selectAll
            editor.onEscape = onEscape
            editor.delegate = context.coordinator
            scroll.documentView = editor
            return scroll
        }

        func updateNSView(_ view: NSScrollView, context: Context) {
            context.coordinator.parent = self
            if let editor = view.documentView as? AgentNoteNativeTextView {
                editor.isEditable = isEnabled
                if editor.string != text, !editor.hasMarkedText() {
                    editor.string = text
                }
                editor.onEscape = onEscape
            }
        }

        func makeCoordinator() -> Coordinator {
            Coordinator(self)
        }

        @MainActor
        final class Coordinator: NSObject, NSTextViewDelegate {
            var parent: AgentNoteTextEditor
            init(_ parent: AgentNoteTextEditor) {
                self.parent = parent
            }

            func textDidChange(_ notification: Notification) {
                if let editor = notification.object as? NSTextView {
                    parent.text = editor.string
                }
            }
        }
    }

    final class AgentNoteNativeTextView: NSTextView {
        var selectOnFocus = false
        var onEscape: (() -> Void)?
        private var focusTask: Task<Void, Never>?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            focusTask?.cancel()
            guard let window else { return }
            focusTask = Task { @MainActor [weak self, weak window] in
                await Task.yield()
                guard !Task.isCancelled, let self, let window, self.window === window else { return }
                window.makeFirstResponder(self)
                if selectOnFocus {
                    selectAll(nil)
                }
            }
        }

        override func cancelOperation(_: Any?) {
            onEscape?()
        }
    }

#else
    struct AgentNoteTextEditor: UIViewRepresentable {
        @Environment(\.isEnabled) private var isEnabled
        @Binding var text: String
        let selectAll: Bool
        let onEscape: () -> Void

        func makeUIView(context: Context) -> UITextView {
            let editor = AgentNoteNativeTextView()
            editor.selectOnFocus = selectAll
            editor.backgroundColor = .clear
            editor.font = .preferredFont(forTextStyle: .body)
            editor.adjustsFontForContentSizeCategory = true
            editor.textContainerInset = .init(top: 12, left: 10, bottom: 12, right: 10)
            editor.text = text
            editor.delegate = context.coordinator
            return editor
        }

        func updateUIView(_ editor: UITextView, context: Context) {
            context.coordinator.parent = self
            editor.isEditable = isEnabled
            if editor.text != text, editor.markedTextRange == nil {
                editor.text = text
            }
        }

        func makeCoordinator() -> Coordinator {
            Coordinator(self)
        }

        final class Coordinator: NSObject, UITextViewDelegate {
            var parent: AgentNoteTextEditor
            init(_ parent: AgentNoteTextEditor) {
                self.parent = parent
            }

            func textViewDidChange(_ view: UITextView) {
                parent.text = view.text
            }
        }
    }

    final class AgentNoteNativeTextView: UITextView {
        var selectOnFocus = false
        private var focusTask: Task<Void, Never>?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            focusTask?.cancel()
            guard window != nil else { return }
            focusTask = Task { @MainActor [weak self] in
                await Task.yield()
                guard !Task.isCancelled, let self, window != nil else { return }
                becomeFirstResponder()
                if selectOnFocus {
                    selectAll(nil)
                }
            }
        }
    }
#endif

private enum NoteShortcut { case showAgentNotes, newAgentNote, closeTab }

private extension View {
    @ViewBuilder
    func noteKeyboardShortcut(_ action: NoteShortcut) -> some View {
        #if os(macOS)
            switch action {
            case .showAgentNotes: macKeyboardShortcut(.showAgentNotes)
            case .newAgentNote: macKeyboardShortcut(.newAgentNote)
            case .closeTab: macKeyboardShortcut(.closeTab)
            }
        #else
            self
        #endif
    }
}
