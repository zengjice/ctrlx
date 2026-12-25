#if os(macOS)
    import AppKit
    import Dependencies
    import SwiftUI
    import UniformTypeIdentifiers

    /// NSTextView owns IME composition; Return is intercepted only before composition starts.
    public struct ChatTextComposer: NSViewRepresentable {
        @Binding public var text: String
        let autoFocus: Bool
        let focusID: String?
        let undoID: String?
        let onFocus: () -> Void
        let onBlur: () -> Void
        let onCompositionChange: (Bool) -> Void
        let send: () -> Void
        let dismiss: () -> Void
        var receiveImages: (([AgentWorkflowImageSource]) -> Void)?
        var pasteError: ((String) -> Void)?

        func onImagePaste(receive: @escaping ([AgentWorkflowImageSource]) -> Void, error: @escaping (String) -> Void) -> Self {
            var copy = self
            copy.receiveImages = receive
            copy.pasteError = error
            return copy
        }

        var accessibilityID = "orbie-panel-draft"
        var accessibilityLabel = "Message to the selected Agent"

        public init(text: Binding<String>, autoFocus: Bool = true, focusID: String?, undoID: String? = nil, onFocus: @escaping () -> Void = { }, onBlur: @escaping () -> Void = { }, onCompositionChange: @escaping (Bool) -> Void = { _ in }, send: @escaping () -> Void, dismiss: @escaping () -> Void, accessibilityID: String = "orbie-panel-draft", accessibilityLabel: String = "Message to the selected Agent") {
            self._text = text
            self.autoFocus = autoFocus
            self.focusID = focusID
            self.undoID = undoID
            self.onFocus = onFocus
            self.onBlur = onBlur
            self.onCompositionChange = onCompositionChange
            self.send = send
            self.dismiss = dismiss
            self.accessibilityID = accessibilityID
            self.accessibilityLabel = accessibilityLabel
        }

        public func makeNSView(context: Context) -> NSScrollView {
            let scroll = ComposerScrollView()
            scroll.drawsBackground = false
            scroll.hasVerticalScroller = true
            scroll.autohidesScrollers = true
            let view = TextView()
            view.isRichText = false
            view.allowsUndo = true
            view.drawsBackground = false
            view.font = .preferredFont(forTextStyle: .body)
            view.textColor = .labelColor
            view.insertionPointColor = .controlAccentColor
            view.textContainerInset = .init(width: 0, height: 4)
            view.isVerticallyResizable = true
            view.isHorizontallyResizable = false
            view.autoresizingMask = [.width]
            view.textContainer?.widthTracksTextView = true
            view.textContainer?.lineFragmentPadding = 0
            view.delegate = context.coordinator
            view.setAccessibilityIdentifier(accessibilityID)
            view.setAccessibilityLabel(accessibilityLabel)
            scroll.documentView = view
            return scroll
        }

        public func updateNSView(_ scroll: NSScrollView, context: Context) {
            guard let view = scroll.documentView as? TextView else { return }
            context.coordinator.parent = self
            view.applyDraftScope(undoID)
            if view.string != text, !view.hasMarkedText() {
                // Native undo ranges refer to the previous draft, not its replacement.
                view.undoManager?.removeAllActions()
                view.string = text
            }
            view.autoFocus = autoFocus
            view.onFocus = onFocus
            view.onBlur = onBlur
            view.onCompositionChange = onCompositionChange
            view.receiveImages = receiveImages
            view.pasteError = pasteError
            view.send = send
            view.dismiss = dismiss
            if view.focusID != focusID {
                view.focusID = focusID
                view.scheduleFocusSync()
            }
        }

        public func sizeThatFits(_ proposal: ProposedViewSize, nsView scroll: NSScrollView, context: Context) -> CGSize? {
            guard let view = scroll.documentView as? TextView else { return nil }
            let width = proposal.width.flatMap { $0.isFinite ? $0 : nil } ?? 560
            let font = view.font ?? .systemFont(ofSize: 14)
            let line = view.layoutManager?.defaultLineHeight(for: font) ?? 20
            let height = (text as NSString).boundingRect(with: .init(width: width, height: .greatestFiniteMagnitude), options: .usesLineFragmentOrigin, attributes: [.font: font]).height + 8
            let visible = min(max(height, line + 8), line * 6 + 8)
            let available = proposal.height.flatMap { $0.isFinite ? max(line + 8, $0) : nil } ?? visible
            return .init(width: width, height: min(visible, available))
        }

        final class ComposerScrollView: NSScrollView {
            override func layout() {
                super.layout()
                guard let view = documentView as? NSTextView else { return }
                // SwiftUI probes multiple widths; only the final clip view bounds
                // may size the live editor and its accessibility frame.
                if view.frame.width != contentSize.width || view.minSize.height != contentSize.height {
                    view.minSize = .init(width: 0, height: contentSize.height)
                    view.setFrameSize(.init(width: contentSize.width, height: max(view.frame.height, contentSize.height)))
                    view.sizeToFit()
                }
            }
        }

        public func makeCoordinator() -> Coordinator {
            Coordinator(self)
        }

        final public class Coordinator: NSObject, NSTextViewDelegate {
            var parent: ChatTextComposer
            init(_ parent: ChatTextComposer) {
                self.parent = parent
            }

            public func textDidChange(_ notification: Notification) {
                guard let view = notification.object as? NSTextView else { return }
                (view as? TextView)?.notifyCompositionIfNeeded()
                parent.text = view.string
            }
        }

        final public class TextView: NSTextView {
            var receiveImages: (([AgentWorkflowImageSource]) -> Void)?
            var pasteError: ((String) -> Void)?
            @Dependency(ClipboardClient.self) private var clipboard

            public override func paste(_ sender: Any?) {
                guard isEditable, !isPendingBlur else { return }
                guard receiveImages != nil else { super.paste(sender)
                    return
                }
                do {
                    if let note = try clipboard.imageNoteContent() {
                        let text = note.blocks.compactMap {
                            if case let .text(value) = $0 {
                                value
                            } else {
                                nil
                            }
                        }.joined()
                        insertText(text, replacementRange: selectedRange())
                        receiveImages?(note.images.map { .image(.init(data: $0.data, format: $0.format == .png ? .png : .jpeg)) })
                        return
                    }
                } catch {
                    pasteError?(error.localizedDescription)
                    return
                }
                let files = NSPasteboard.general.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
                if !files.isEmpty {
                    receiveImages?(files.map(AgentWorkflowImageSource.file))
                } else if let image = clipboard.getImage() {
                    receiveImages?([.image(image)])
                } else {
                    super.paste(sender)
                }
            }

            public override func validateUserInterfaceItem(_ item: any NSValidatedUserInterfaceItem) -> Bool {
                if item.action == #selector(paste(_:)), isPendingBlur {
                    return false
                }
                if
                    item.action == #selector(paste(_:)), isEditable, receiveImages != nil,
                    clipboard.hasImage() || clipboard.hasDataTypes([RoomNoteClipboardClient.contentType, UTType.flatRTFD.identifier]) || NSPasteboard.general.canReadObject(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) {
                    return true
                }
                return super.validateUserInterfaceItem(item)
            }

            private let editorUndoManager = UndoManager()
            private var draftScope: String?
            func applyDraftScope(_ scope: String?) {
                guard let scope, scope != draftScope else { return }
                editorUndoManager.removeAllActions()
                draftScope = scope
            }

            public override var undoManager: UndoManager? {
                editorUndoManager
            }

            public var onFocus: (() -> Void)?
            public var onBlur: (() -> Void)?
            public var onCompositionChange: ((Bool) -> Void)?
            private var reportedComposing = false

            func notifyCompositionIfNeeded() {
                let composing = hasMarkedText()
                guard composing != reportedComposing else { return }
                reportedComposing = composing
                onCompositionChange?(composing)
            }

            public override func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
                super.setMarkedText(string, selectedRange: selectedRange, replacementRange: replacementRange)
                notifyCompositionIfNeeded()
            }

            public override func unmarkText() {
                super.unmarkText()
                notifyCompositionIfNeeded()
            }

            public override func insertText(_ string: Any, replacementRange: NSRange) {
                super.insertText(string, replacementRange: replacementRange)
                notifyCompositionIfNeeded()
            }

            public override func resignFirstResponder() -> Bool {
                let accepted = super.resignFirstResponder()
                notifyCompositionIfNeeded()
                if accepted {
                    isPendingBlur = false
                    onBlur?()
                }
                return accepted
            }

            public override func becomeFirstResponder() -> Bool {
                let accepted = super.becomeFirstResponder()
                if accepted {
                    isPendingBlur = false
                    onFocus?()
                }
                return accepted
            }

            public var autoFocus = true
            public var focusID: String?
            public var send: (() -> Void)?
            public var dismiss: (() -> Void)?
            private var focusSyncGeneration: UInt64 = 0
            private var isPendingBlur = false

            /// Responder transitions invoke `onFocus`/`onBlur` (which mutate SwiftUI
            /// `@State`), so they must run after `updateNSView`/`viewDidMoveToWindow`.
            func scheduleFocusSync() {
                focusSyncGeneration &+= 1
                let generation = focusSyncGeneration
                let targetFocusID = focusID
                let shouldAutoFocus = autoFocus
                if targetFocusID == nil {
                    isPendingBlur = window?.firstResponder === self
                } else {
                    isPendingBlur = false
                }
                guard targetFocusID == nil || shouldAutoFocus else { return }
                Task { @MainActor [weak self] in
                    guard let self, self.focusSyncGeneration == generation, self.focusID == targetFocusID else { return }
                    guard let window = self.window else {
                        self.isPendingBlur = false
                        return
                    }
                    if targetFocusID == nil {
                        self.isPendingBlur = false
                        if window.firstResponder === self {
                            window.makeFirstResponder(nil)
                        }
                        return
                    }
                    guard self.autoFocus, window.isKeyWindow, !self.isHiddenOrHasHiddenAncestor else { return }
                    if window.firstResponder !== self {
                        window.makeFirstResponder(self)
                    }
                }
            }

            public override func viewDidMoveToWindow() {
                super.viewDidMoveToWindow()
                if autoFocus, focusID != nil, window?.isKeyWindow == true {
                    scheduleFocusSync()
                }
            }

            public override func keyDown(with event: NSEvent) {
                guard !isPendingBlur else { return }
                if !hasMarkedText() {
                    if event.keyCode == 36 || event.keyCode == 76 {
                        if event.modifierFlags.intersection([.shift, .option, .control, .command]).isEmpty {
                            send?()
                            return
                        }
                    }
                    if event.keyCode == 53 {
                        dismiss?()
                        return
                    }
                }
                super.keyDown(with: event)
            }
        }
    }

#endif
