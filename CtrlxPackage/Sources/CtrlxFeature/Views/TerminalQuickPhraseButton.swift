#if os(iOS)
    import CtrlxCommon
    import SwiftUI

    @MainActor
    struct TerminalQuickPhraseButton: View {
        let context: TerminalPhraseContext
        @Binding var presentation: TerminalQuickActionPresentation

        var body: some View {
            Button(action: togglePanel) {
                Symbols.textBubbleFill.image
                    .terminalInputControlStyle()
                    .terminalInputHitTarget()
            }
            .buttonStyle(.ctrlxPill)
            .accessibilityLabel("Quick Phrases")
            .accessibilityIdentifier("terminal-quick-phrase-control")
        }

        private func togglePanel() {
            presentation.toggle(.phrases(context))
        }
    }

    @MainActor
    struct TerminalQuickPhrasePanel: View {
        let store: QuickPhraseStore
        let capturedContext: TerminalPhraseContext
        let currentContext: TerminalPhraseContext
        let sendPhrase: @MainActor (TerminalPhraseRequest) -> Bool
        let close: () -> Void
        @Binding var isEditingPhrase: Bool

        @Environment(\.dynamicTypeSize) private var dynamicTypeSize
        @ScaledMetric(relativeTo: .subheadline) private var scaledCardHeight: CGFloat = QuickPhraseGridLayout.iosBaseCardHeight
        @State private var hasSubmitted = false
        @State private var errorMessage: String?
        @State private var editingPhrase: QuickPhrase?

        private var isAccessibilitySize: Bool {
            dynamicTypeSize.isAccessibilitySize
        }

        private var cardHeight: CGFloat {
            QuickPhraseGridLayout.resolvedIOSCardHeight(scaledCardHeight)
        }

        private var reorderAxis: Axis {
            QuickPhraseGridLayout.reorderAxis(isAccessibilitySize: isAccessibilitySize)
        }

        private var unavailableReason: String? {
            guard capturedContext.hasSameInput(as: currentContext) else {
                return "The pane or input changed. Reopen the phrase panel."
            }
            return currentContext.unavailableReason
        }

        var body: some View {
            if isEditingPhrase {
                QuickPhraseEditor(store: store, phrase: editingPhrase) {
                    isEditingPhrase = false
                    editingPhrase = nil
                }
            } else {
                phraseList
            }
        }

        private var phraseList: some View {
            VStack(spacing: 0) {
                TerminalQuickActionPanelHeader(title: "Quick Phrases", close: close) {
                    Button { beginEditing(nil) } label: {
                        Label("Add Phrase", symbol: .plus).labelStyle(.iconOnly)
                    }
                    .buttonStyle(.ctrlxToolbarIcon)
                    .disabled(store.loadError != nil)
                    .accessibilityIdentifier("terminal-quick-phrase-add")
                }
                Divider()
                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        if let message = store.loadError ?? unavailableReason {
                            Text(message)
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                        if store.phrases.isEmpty {
                            ContentUnavailableView(
                                "No Quick Phrases",
                                symbol: .textBubbleFill,
                                description: "Add phrases to reuse in any terminal window."
                            ) {
                                Button { beginEditing(nil) } label: {
                                    Label("Add Phrase", symbol: .plus)
                                }
                                .buttonStyle(.bordered)
                                .disabled(store.loadError != nil)
                                .accessibilityIdentifier("terminal-quick-phrase-empty-add")
                            }
                        } else {
                            LazyVGrid(
                                columns: QuickPhraseGridLayout.columns(isAccessibilitySize: isAccessibilitySize),
                                spacing: QuickPhraseGridLayout.gridSpacing
                            ) {
                                ForEach(store.phrases) { phrase in
                                    phraseCard(phrase)
                                }
                            }
                            Text("Tap to send with Return. Drag to reorder. Long-press to preview, Edit, or Delete. Existing terminal input is kept.")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                        if let errorMessage {
                            Text(errorMessage).font(.footnote).foregroundStyle(.red)
                        }
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 12)
                }
            }
        }

        private func phraseCard(_ phrase: QuickPhrase) -> some View {
            let radius = QuickPhraseGridLayout.cardCornerRadius
            return Button { send(phrase) } label: {
                Text(phrase.text)
                    .font(.subheadline.weight(.medium))
                    .lineLimit(QuickPhraseGridLayout.cardLineLimit)
                    .truncationMode(.tail)
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .frame(maxWidth: .infinity, minHeight: cardHeight, maxHeight: cardHeight, alignment: .leading)
                    .ctrlxSurface(.card, cornerRadius: radius)
                    .contentShape(.rect(cornerRadius: radius))
            }
            .buttonStyle(.ctrlxPressable(pressedScale: 0.98, cornerRadius: radius))
            // Offline phrases remain manageable; send() checks availability.
            .disabled(hasSubmitted || store.loadError != nil)
            .foregroundStyle(unavailableReason == nil ? Color.primary : .secondary)
            .contentShape(.contextMenuPreview, RoundedRectangle(cornerRadius: radius, style: .continuous))
            .accessibilityIdentifier("terminal-quick-phrase-\(phrase.id)")
            .contextMenu {
                Button {
                    beginEditing(phrase)
                } label: {
                    Label("Edit", symbol: .pencil)
                }
                Button(role: .destructive) {
                    remove(phrase)
                } label: {
                    Label("Delete", symbol: .trash)
                }
            } preview: {
                phrasePreview(phrase)
            }
            .quickPhraseReordering(phrase, store: store, axis: reorderAxis) { errorMessage = $0 }
        }

        private func phrasePreview(_ phrase: QuickPhrase) -> some View {
            Text(QuickPhraseGridLayout.contextPreviewText(for: phrase.text))
                .font(.subheadline.weight(.medium))
                .foregroundStyle(unavailableReason == nil ? Color.primary : .secondary)
                .lineLimit(QuickPhraseGridLayout.previewLineLimit)
                .truncationMode(.middle)
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
                .frame(minWidth: 220, idealWidth: 280, maxWidth: 320, alignment: .leading)
                .padding(14)
                .ctrlxSurface(.card, cornerRadius: CtrlxCornerRadius.md)
        }

        private func send(_ phrase: QuickPhrase) {
            guard !hasSubmitted, !isEditingPhrase, unavailableReason == nil else { return }
            let request = TerminalPhraseRequest(phrase: phrase, context: currentContext)
            guard sendPhrase(request) else {
                errorMessage = "Phrase not sent. The pane, input, or connection changed."
                return
            }
            hasSubmitted = true
            close()
        }

        private func remove(_ phrase: QuickPhrase) {
            do {
                try store.remove(phrase.id)
            } catch {
                errorMessage = error.localizedDescription
            }
        }

        private func beginEditing(_ phrase: QuickPhrase?) {
            editingPhrase = phrase
            errorMessage = nil
            isEditingPhrase = true
        }
    }

    @MainActor
    private struct QuickPhraseEditor: View {
        let store: QuickPhraseStore
        let phrase: QuickPhrase?
        /// Returns to the phrase list; never dismisses the surrounding session.
        let finish: () -> Void
        @State private var text: String
        @State private var errorMessage: String?
        @FocusState private var isFocused: Bool

        init(store: QuickPhraseStore, phrase: QuickPhrase?, finish: @escaping () -> Void) {
            self.store = store
            self.phrase = phrase
            self.finish = finish
            _text = State(initialValue: phrase?.text ?? "")
        }

        var body: some View {
            VStack(spacing: 0) {
                HStack {
                    Button("Cancel", action: finish)
                        .accessibilityIdentifier("terminal-quick-phrase-cancel")
                    Spacer()
                    Text(phrase == nil ? "Add Phrase" : "Edit Phrase").font(.headline)
                    Spacer()
                    Button("Save", action: save)
                        .disabled(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        .accessibilityIdentifier("terminal-quick-phrase-save")
                }
                .padding(16)
                Divider()
                Form {
                    Section {
                        TextField("Phrase", text: $text)
                            .focused($isFocused)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .submitLabel(.done)
                            .onSubmit(save)
                            .accessibilityIdentifier("terminal-quick-phrase-text")
                    } footer: {
                        Text("Saved on this iPhone for all windows. Use a single line; saving does not send it.")
                    }
                    if let errorMessage {
                        Text(errorMessage).foregroundStyle(.red)
                    }
                }
                .scrollContentBackground(.hidden)
            }
            .task { isFocused = true }
        }

        private func save() {
            do {
                if let phrase {
                    try store.update(phrase, text: text)
                } else {
                    try store.add(text)
                }
                finish()
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }
#endif
