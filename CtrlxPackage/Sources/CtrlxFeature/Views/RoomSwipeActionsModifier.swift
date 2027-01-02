#if os(iOS)
    import CtrlxCommon
    import CtrlxNetworking
    import SwiftUI

    /// Leaves long-press gestures to the List's native session reordering.
    @MainActor
    struct RoomSwipeActionsModifier: ViewModifier {
        let session: RemoteRoom
        let inputState: ViewerWorkspaceInputState?
        let isDisabled: Bool
        let isClosingRoom: Bool
        var supportsPinning = false
        let onRename: (String, String) -> Void
        let onSetDescription: (String, String?) -> Void
        let onSetEmoji: (String, String?) -> Void
        let onSetColor: (String, RoomColor?) -> Void
        let onSetState: (String, CLIRoomState?) -> Void
        var onSetPinned: (RemoteRoomPinTarget, Bool) -> Void = { _, _ in }
        var onPromoteToRoom: (() -> Void)?
        let onClose: (String) -> Void

        @State private var isShowingMore = false
        @State private var pendingAction: MoreAction?
        @State private var moreActionHandler: ((MoreAction) -> Void)?
        @State private var isEditingName = false
        @State private var editedName = ""
        @State private var pendingRename: ((String) -> Void)?
        @State private var isEditingDescription = false
        @State private var editedDescription = ""
        @State private var pendingDescription: ((String?) -> Void)?
        @State private var isEditingEmoji = false
        @State private var editedEmoji = ""
        @State private var pendingEmoji: ((String?) -> Void)?
        @Environment(IOSSettings.self) private var settings

        private enum MoreAction {
            case promoteToRoom
            case setPinned(Bool)
            case editDescription
            case removeDescription
            case editEmoji
            case removeEmoji
            case setColor(RoomColor?)
            case setState(CLIRoomState?)
        }

        func body(content: Content) -> some View {
            content
                // Leading swipe (finger right): Pin/Unpin with full-swipe convenience.
                .swipeActions(edge: .leading, allowsFullSwipe: true) {
                    if supportsPinning, !isDisabled {
                        Button {
                            let target = RemoteRoomPinTarget.capture(session: session, inputState: inputState)
                            onSetPinned(target, !session.isPinned)
                        } label: {
                            Label(session.isPinned ? "Unpin" : "Pin", symbol: session.isPinned ? .pinSlash : .pin)
                        }
                        .tint(.orange)
                        .accessibilityLabel(session.isPinned ? "Unpin Folder" : "Pin Folder")
                        .accessibilityIdentifier("toggle-pin-session")
                    }
                }
                // Trailing swipe (finger left): explicit tap required for destructive Close.
                .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                    // Closing is asynchronous and may need confirmation; don't optimistically remove the row.
                    Button {
                        onClose(session.sessionName)
                    } label: {
                        Label("Close", symbol: .folderBadgeMinus)
                    }
                    .tint(.red)
                    .disabled(isDisabled || isClosingRoom)
                    .accessibilityLabel("Close Folder")
                    .accessibilityIdentifier("close-session")

                    Button {
                        beginMoreActions()
                    } label: {
                        Label("More", symbol: .ellipsisCircle)
                    }
                    .tint(.gray)
                    .disabled(isDisabled)
                    .accessibilityIdentifier("session-more-actions")

                    Button {
                        editedName = session.sessionName
                        pendingRename = { [sessionName = session.sessionName, onRename] name in
                            guard name != sessionName else { return }
                            onRename(sessionName, name)
                        }
                        isEditingName = true
                    } label: {
                        Label("Rename", symbol: .pencil)
                    }
                    .tint(.blue)
                    .disabled(isDisabled)
                    .accessibilityLabel("Rename Folder Label")
                    .accessibilityIdentifier("rename-session")
                }
                .sheet(isPresented: $isShowingMore, onDismiss: performPendingAction) {
                    moreActions
                        .preferredColorScheme(settings.appearanceMode.colorScheme)
                }
                .modifier(TextEntryPresentation(
                    isPresented: $isEditingName,
                    title: "Rename Folder Label",
                    message: "Enter a new label for this folder session",
                    placeholder: "Folder Label",
                    text: $editedName,
                    onSave: { raw in
                        let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                        pendingRename?(name)
                        pendingRename = nil
                    }
                ))
                .modifier(TextEntryPresentation(
                    isPresented: $isEditingDescription,
                    title: "Folder Description",
                    message: "Enter a custom description for this folder",
                    placeholder: "Description",
                    text: $editedDescription,
                    onSave: { raw in
                        guard !isDisabled else { return }
                        let description = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                        pendingDescription?(description.isEmpty ? nil : description)
                        pendingDescription = nil
                    }
                ))
                .sheet(isPresented: $isEditingEmoji) {
                    CtrlxEmojiPicker(selectedEmoji: Binding(
                        get: { editedEmoji },
                        set: { emoji in
                            editedEmoji = emoji
                            guard !isDisabled, RoomEmoji.isValid(emoji) else { return }
                            isEditingEmoji = false
                            pendingEmoji?(emoji)
                            pendingEmoji = nil
                        }
                    ))
                    .presentationDetents([.medium, .large])
                    .presentationDragIndicator(.visible)
                    .preferredColorScheme(settings.appearanceMode.colorScheme)
                }
        }

        private var moreActions: some View {
            NavigationStack {
                List {
                    if onPromoteToRoom != nil {
                        Section {
                            Button {
                                select(.promoteToRoom)
                            } label: {
                                Label("Promote to Room", symbol: .rectangleStackBadgePlus)
                            }
                            .disabled(isDisabled)
                            .accessibilityIdentifier("more-promote-to-room")
                        }
                    }
                    if supportsPinning {
                        Section {
                            Button {
                                select(.setPinned(!session.isPinned))
                            } label: {
                                Label(
                                    session.isPinned ? "Unpin Folder" : "Pin Folder",
                                    symbol: session.isPinned ? .pinSlash : .pin
                                )
                            }
                            .disabled(isDisabled)
                            .accessibilityIdentifier("more-toggle-pin-session")
                        }
                    }
                    Section {
                        DescriptionContextMenuButtons(
                            currentDescription: session.customDescription,
                            isDisabled: isDisabled,
                            onEdit: { select(.editDescription) },
                            onRemove: { select(.removeDescription) }
                        )
                        EmojiContextMenuButtons(
                            currentEmoji: session.customEmoji,
                            isDisabled: isDisabled,
                            onEdit: { select(.editEmoji) },
                            onRemove: { select(.removeEmoji) }
                        )
                    }
                    Section {
                        ColorContextMenuButtons(
                            currentColor: session.customColor,
                            isDisabled: isDisabled
                        ) { select(.setColor($0)) }
                        StateContextMenuButtons(
                            currentState: session.displayedState,
                            hasOverride: session.cliSessionState != nil,
                            isDisabled: isDisabled
                        ) { select(.setState($0)) }
                    }
                }
                .navigationTitle(session.sessionName)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Cancel") { isShowingMore = false }
                    }
                }
            }
            .presentationDetents([.medium, .large])
            .presentationDragIndicator(.visible)
        }

        private func select(_ action: MoreAction) {
            pendingAction = action
            isShowingMore = false
        }

        private func performPendingAction() {
            let action = pendingAction
            pendingAction = nil
            let handler = moreActionHandler
            moreActionHandler = nil
            guard !isDisabled, let action else { return }
            // Wait for More to dismiss before presenting an editor or a command error.
            handler?(action)
        }

        private func beginMoreActions() {
            let capturedPinTarget = RemoteRoomPinTarget.capture(session: session, inputState: inputState)
            moreActionHandler = { [session, capturedPinTarget, onPromoteToRoom, onSetPinned, onSetDescription, onSetEmoji, onSetColor, onSetState] action in
                switch action {
                case .promoteToRoom:
                    onPromoteToRoom?()
                case let .setPinned(pinned):
                    onSetPinned(capturedPinTarget, pinned)
                case .editDescription:
                    editedDescription = session.customDescription ?? ""
                    pendingDescription = { onSetDescription(session.sessionName, $0) }
                    isEditingDescription = true
                case .removeDescription:
                    onSetDescription(session.sessionName, nil)
                case .editEmoji:
                    editedEmoji = session.customEmoji ?? ""
                    pendingEmoji = { onSetEmoji(session.sessionName, $0) }
                    isEditingEmoji = true
                case .removeEmoji:
                    onSetEmoji(session.sessionName, nil)
                case let .setColor(color):
                    onSetColor(session.sessionName, color)
                case let .setState(state):
                    onSetState(session.sessionName, state)
                }
            }
            isShowingMore = true
        }
    }
#endif
