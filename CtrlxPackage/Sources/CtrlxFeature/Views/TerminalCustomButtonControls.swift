#if os(iOS)
    import CtrlxCommon
    import SwiftUI

    @MainActor
    struct TerminalCustomButtonControl: View {
        let button: TerminalCustomButton
        let store: TerminalCustomButtonStore
        let context: TerminalPhraseContext
        let isInputEnabled: Bool
        var onEdit: ((TerminalCustomButton) -> Void)?
        let send: (TerminalCustomButtonRequest) -> Bool
        @State private var errorMessage: String?
        @State private var sendFeedbackTrigger = 0

        var body: some View {
            Button(action: sendButton) {
                Text(button.name)
                    .lineLimit(1)
                    .frame(minWidth: 20)
                    .terminalInputControlStyle(fixedWidth: false)
                    .terminalInputHitTarget()
            }
            .buttonStyle(.ctrlxPill)
            // Keep management available offline; only the tap action is gated.
            .opacity(isInputEnabled && context.canSend ? 1 : 0.4)
            .sensoryFeedback(.impact(weight: .light), trigger: sendFeedbackTrigger)
            .contextMenu {
                if let onEdit {
                    Button {
                        onEdit(button)
                    } label: {
                        Label("Edit Button…", symbol: .pencil)
                    }
                }
                Button(role: .destructive, action: deleteButton) {
                    Label("Delete Button", symbol: .trash)
                }
            }
            .accessibilityHint("Tap to execute. Press and hold for options to edit or delete.")
            .accessibilityAction(named: "Edit") { onEdit?(button) }
            .accessibilityAction(named: "Delete", deleteButton)
            .accessibilityIdentifier("terminal-custom-button-\(button.id)")
            .alert("Could Not Delete Button", isPresented: Binding(
                get: { errorMessage != nil },
                set: { presented in
                    if !presented {
                        errorMessage = nil
                    }
                }
            )) {
                Button("OK", role: .cancel) { }
            } message: {
                Text(errorMessage ?? "")
            }
        }

        private func sendButton() {
            guard isInputEnabled else { return }
            if send(TerminalCustomButtonRequest(button: button, context: context)) {
                sendFeedbackTrigger &+= 1
            }
        }

        private func deleteButton() {
            do { try store.remove(button.id) }
            catch { errorMessage = error.localizedDescription }
        }
    }

    @MainActor
    struct TerminalCustomButtonEditor: View {
        let store: TerminalCustomButtonStore
        let editing: TerminalCustomButton?
        let close: () -> Void
        @State private var name: String
        @State private var text: String
        @State private var usesKey: Bool
        @State private var key: TerminalCustomButton.Key
        @State private var sendReturn: Bool
        @State private var errorMessage: String?
        @FocusState private var nameFocused: Bool

        init(store: TerminalCustomButtonStore, editing: TerminalCustomButton? = nil, close: @escaping () -> Void) {
            self.store = store
            self.editing = editing
            self.close = close
            self._name = State(initialValue: editing?.name ?? "")
            switch editing?.action {
            case let .text(initialText, initialSendReturn):
                self._text = State(initialValue: initialText)
                self._usesKey = State(initialValue: false)
                self._key = State(initialValue: .tab)
                self._sendReturn = State(initialValue: initialSendReturn)
            case let .key(initialKey):
                self._text = State(initialValue: "")
                self._usesKey = State(initialValue: true)
                self._key = State(initialValue: initialKey)
                self._sendReturn = State(initialValue: true)
            case nil:
                self._text = State(initialValue: "")
                self._usesKey = State(initialValue: false)
                self._key = State(initialValue: .tab)
                self._sendReturn = State(initialValue: true)
            }
        }

        var body: some View {
            VStack(spacing: 0) {
                HStack {
                    Button("Cancel", action: close)
                        .frame(minHeight: 44)
                    Spacer()
                    Text(editing == nil ? "Add Button" : "Edit Button").font(.headline)
                    Spacer()
                    Button("Save", action: save)
                        .fontWeight(.semibold)
                        .frame(minHeight: 44)
                        .disabled(store.loadError != nil)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 6)
                Divider()
                Form {
                    Section {
                        TextField("Button Name", text: $name)
                            .focused($nameFocused)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .accessibilityIdentifier("terminal-custom-button-name")
                        Picker("Action", selection: $usesKey) {
                            Text("Text").tag(false)
                            Text("Special Key").tag(true)
                        }
                        .pickerStyle(.segmented)
                        if usesKey {
                            Picker("Key", selection: $key) {
                                ForEach(TerminalCustomButton.Key.allCases) { key in
                                    Text(key.title).tag(key)
                                }
                            }
                            .pickerStyle(.menu)
                        } else {
                            TextField("Text to Send", text: $text)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                                .accessibilityIdentifier("terminal-custom-button-text")
                            Toggle("Auto Send", isOn: $sendReturn)
                                .accessibilityIdentifier("terminal-custom-button-auto-send")
                        }
                    } footer: {
                        VStack(alignment: .leading, spacing: 8) {
                            if !usesKey {
                                Text(sendReturn
                                    ? "Tapping this button enters the text and presses Return."
                                    : "Tapping this button only enters the text. Continue editing, then tap Send when ready.")
                            }
                            Text("Saved on this device for all windows. Saving does not send input. Press and hold a custom button to edit or delete it.")
                        }
                    }
                    if let error = store.loadError ?? errorMessage {
                        Section { Text(error).foregroundStyle(.red) }
                    }
                }
                .scrollContentBackground(.hidden)
            }
            .task { nameFocused = true }
        }

        private func save() {
            do {
                let action: TerminalCustomButton.Action = usesKey ? .key(key) : .text(text, sendReturn: sendReturn)
                if let editing {
                    try store.update(id: editing.id, expected: editing, name: name, action: action)
                } else {
                    try store.add(name: name, action: action)
                }
                close()
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }
#endif
