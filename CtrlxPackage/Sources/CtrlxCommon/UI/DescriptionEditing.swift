import CtrlxNetworking
import SwiftUI

/// Context menu buttons for adding, editing, and removing a window description.
public struct DescriptionContextMenuButtons: View {
    let currentDescription: String?
    let isDisabled: Bool
    let onEdit: () -> Void
    let onRemove: () -> Void

    public init(
        currentDescription: String?,
        isDisabled: Bool,
        onEdit: @escaping () -> Void,
        onRemove: @escaping () -> Void
    ) {
        self.currentDescription = currentDescription
        self.isDisabled = isDisabled
        self.onEdit = onEdit
        self.onRemove = onRemove
    }

    public var body: some View {
        Button {
            onEdit()
        } label: {
            if currentDescription != nil {
                Label("Edit Description", symbol: .pencil)
            } else {
                Label("Add Description", symbol: .pencil)
            }
        }
        .disabled(isDisabled)

        if currentDescription != nil {
            Button(role: .destructive) {
                onRemove()
            } label: {
                Label("Remove Description", symbol: .xmark)
            }
            .disabled(isDisabled)
        }
    }
}

/// View modifier that adds session rename, description, and emoji context menu
/// items (and their backing UI) to a view.
///
/// The description alert and the emoji popover are attached at the same view
/// level (per-row), which ensures the description alert's TextField gets focus
/// correctly on macOS and the emoji popover anchors to the right-clicked /
/// long-pressed row.
///
/// "Set/Edit Emoji" presents a ``CtrlxEmojiPicker`` — anchored to the row as
/// a popover on macOS, as a half/large detent sheet on iOS (an anchored popover
/// is too cramped to be usable at iPhone screen widths).
///
/// Callers can supply additional context menu items via the `additionalMenu`
/// parameter. These items appear above the description editing buttons.
public struct DescriptionEditingModifier<AdditionalMenu: View>: ViewModifier {
    let sessionName: String
    let currentDescription: String?
    let currentEmoji: String?
    let isDisabled: Bool
    let onRename: (String, String) -> Void
    let onSetDescription: (String, String?) -> Void
    let onSetEmoji: (String, String?) -> Void
    let additionalMenu: AdditionalMenu

    @Binding private var isRenameRequested: Bool
    @State private var isEditingDescription = false
    @State private var editedDescription = ""
    @State private var pendingDescription: ((String?) -> Void)?
    @State private var isEditingName = false
    @State private var editedName = ""
    @State private var pendingRename: ((String) -> Void)?
    @State private var isEditingEmoji = false
    @State private var editedEmoji = ""
    @State private var pendingEmoji: ((String?) -> Void)?

    public init(
        sessionName: String,
        currentDescription: String?,
        currentEmoji: String? = nil,
        isDisabled: Bool = false,
        renameRequest: Binding<Bool> = .constant(false),
        onRename: @escaping (String, String) -> Void,
        onSetDescription: @escaping (String, String?) -> Void,
        onSetEmoji: @escaping (String, String?) -> Void = { _, _ in },
        @ViewBuilder additionalMenu: () -> AdditionalMenu
    ) {
        self.sessionName = sessionName
        self.currentDescription = currentDescription
        self.currentEmoji = currentEmoji
        self.isDisabled = isDisabled
        _isRenameRequested = renameRequest
        self.onRename = onRename
        self.onSetDescription = onSetDescription
        self.onSetEmoji = onSetEmoji
        self.additionalMenu = additionalMenu()
    }

    public func body(content: Content) -> some View {
        return content
            .contextMenu {
                Button {
                    beginRenaming()
                } label: {
                    Label("Rename Folder Label…", symbol: .pencil)
                }
                .disabled(isDisabled)

                Divider()

                DescriptionContextMenuButtons(
                    currentDescription: currentDescription,
                    isDisabled: isDisabled,
                    onEdit: {
                        editedDescription = currentDescription ?? ""
                        pendingDescription = { [sessionName, onSetDescription] in onSetDescription(sessionName, $0) }
                        isEditingDescription = true
                    },
                    onRemove: {
                        onSetDescription(sessionName, nil)
                    }
                )

                EmojiContextMenuButtons(
                    currentEmoji: currentEmoji,
                    isDisabled: isDisabled,
                    onEdit: {
                        editedEmoji = currentEmoji ?? ""
                        pendingEmoji = { [sessionName, onSetEmoji] in onSetEmoji(sessionName, $0) }
                        isEditingEmoji = true
                    },
                    onRemove: {
                        onSetEmoji(sessionName, nil)
                    }
                )

                additionalMenu
            }
            .modifier(TextEntryPresentation(
                isPresented: $isEditingName,
                title: "Rename Folder Label",
                message: "Enter a new label for this folder session",
                placeholder: "Folder Label",
                text: $editedName,
                onSave: { raw in
                    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                    pendingRename?(trimmed)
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
                    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                    pendingDescription?(trimmed.isEmpty ? nil : trimmed)
                    pendingDescription = nil
                }
            ))
            .modifier(EmojiEntryPresentation(
                isPresented: $isEditingEmoji,
                editedEmoji: $editedEmoji,
                sessionName: sessionName,
                onSetEmoji: { _, emoji in
                    pendingEmoji?(emoji)
                    pendingEmoji = nil
                }
            ))
            .onChange(of: isRenameRequested) { _, requested in
                guard requested else { return }
                isRenameRequested = false
                beginRenaming()
            }
    }

    private func beginRenaming() {
        guard !isDisabled else { return }
        editedName = sessionName
        pendingRename = { [sessionName, onRename] name in
            guard name != sessionName else { return }
            onRename(sessionName, name)
        }
        isEditingName = true
    }
}

public extension DescriptionEditingModifier where AdditionalMenu == EmptyView {
    init(
        sessionName: String,
        currentDescription: String?,
        currentEmoji: String? = nil,
        isDisabled: Bool = false,
        onRename: @escaping (String, String) -> Void,
        onSetDescription: @escaping (String, String?) -> Void,
        onSetEmoji: @escaping (String, String?) -> Void = { _, _ in }
    ) {
        self.init(
            sessionName: sessionName,
            currentDescription: currentDescription,
            currentEmoji: currentEmoji,
            isDisabled: isDisabled,
            onRename: onRename,
            onSetDescription: onSetDescription,
            onSetEmoji: onSetEmoji,
            additionalMenu: { EmptyView() }
        )
    }
}

/// Presents the ``CtrlxEmojiPicker`` view: an anchored popover on macOS
/// where it sits next to the right-clicked row at a fixed size, and a
/// half-height detent sheet on iOS where a tiny anchored popover would crop
/// the grid.
private struct EmojiEntryPresentation: ViewModifier {
    @Binding var isPresented: Bool
    @Binding var editedEmoji: String
    let sessionName: String
    let onSetEmoji: (String, String?) -> Void

    func body(content: Content) -> some View {
        #if os(macOS)
            content.popover(isPresented: $isPresented, arrowEdge: .leading) {
                CtrlxEmojiPicker(selectedEmoji: pickerBinding)
                    .frame(width: 360, height: 380)
            }
        #else
            content.sheet(isPresented: $isPresented) {
                CtrlxEmojiPicker(selectedEmoji: pickerBinding)
                    .presentationDetents([.medium, .large])
                    .presentationDragIndicator(.visible)
            }
        #endif
    }

    /// The picker writes the chosen glyph through this binding. The setter is
    /// only called by the picker (not by our own `editedEmoji = …` assignments
    /// in the menu's onEdit), so a single user-initiated tap reliably commits
    /// and dismisses without echoing the seed value back.
    private var pickerBinding: Binding<String> {
        Binding<String>(
            get: { editedEmoji },
            set: { newValue in
                editedEmoji = newValue
                guard RoomEmoji.isValid(newValue) else { return }
                isPresented = false
                onSetEmoji(sessionName, newValue)
            }
        )
    }
}
