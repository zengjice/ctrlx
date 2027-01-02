import CtrlxNetworking
import Dependencies
import SwiftUI
#if os(macOS)
    import AppKit

    struct AgentNoteTextEditor: NSViewRepresentable {
        @Environment(\.isEnabled) private var isEnabled
        @Binding var content: RoomNoteContent
        let selectAll: Bool
        let supportsImages: Bool
        let onError: (String) -> Void
        let onEscape: () -> Void
        var onCopyNote: (() -> Void)?

        func makeNSView(context: Context) -> NSScrollView {
            let scroll = NSScrollView()
            scroll.drawsBackground = false
            scroll.hasVerticalScroller = true
            scroll.autohidesScrollers = true
            let editor = AgentNoteNativeTextView()
            editor.isRichText = true
            editor.importsGraphics = false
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
            editor.textStorage?.setAttributedString(RoomNoteRichText.attributed(content))
            editor.refreshAttachmentState(hasAttachments: !content.images.isEmpty)
            context.coordinator.lastSyncedContent = content
            editor.typingAttributes = RoomNoteRichText.textAttributes
            editor.selectOnFocus = selectAll
            editor.supportsImages = supportsImages
            editor.onError = onError
            editor.onEscape = onEscape
            editor.onCopyNote = onCopyNote
            editor.delegate = context.coordinator
            scroll.documentView = editor
            return scroll
        }

        func updateNSView(_ view: NSScrollView, context: Context) {
            context.coordinator.parent = self
            guard let editor = view.documentView as? AgentNoteNativeTextView else { return }
            if editor.isEditable != isEnabled {
                editor.isEditable = isEnabled
            }
            if context.coordinator.lastSyncedContent != content, !editor.hasMarkedText() {
                if (try? RoomNoteRichText.content(editor.attributedString())) != content {
                    editor.textStorage?.setAttributedString(RoomNoteRichText.attributed(content, width: editor.imageWidth))
                    editor.refreshAttachmentState(hasAttachments: !content.images.isEmpty)
                }
                context.coordinator.lastSyncedContent = content
            }
            editor.supportsImages = supportsImages
            editor.onError = onError
            editor.onEscape = onEscape
            editor.onCopyNote = onCopyNote
        }

        func makeCoordinator() -> Coordinator {
            Coordinator(self)
        }

        @MainActor
        final class Coordinator: NSObject, NSTextViewDelegate {
            var parent: AgentNoteTextEditor
            var lastSyncedContent: RoomNoteContent
            init(_ parent: AgentNoteTextEditor) {
                self.parent = parent
                self.lastSyncedContent = parent.content
            }

            func textDidChange(_ notification: Notification) {
                guard let editor = notification.object as? AgentNoteNativeTextView else { return }
                do {
                    let parsed = try RoomNoteRichText.content(editor.attributedString())
                    lastSyncedContent = parsed
                    editor.refreshAttachmentState(hasAttachments: !parsed.images.isEmpty)
                    parent.content = parsed
                } catch {
                    editor.textStorage?.setAttributedString(RoomNoteRichText.attributed(parent.content, width: editor.imageWidth))
                    editor.refreshAttachmentState(hasAttachments: !parent.content.images.isEmpty)
                    lastSyncedContent = parent.content
                    parent.onError(error.localizedDescription)
                }
            }
        }
    }

    final class AgentNoteNativeTextView: NSTextView {
        @Dependency(RoomNoteClipboardClient.self) private var clipboard
        var selectOnFocus = false
        var supportsImages = true
        var onError: ((String) -> Void)?
        var onEscape: (() -> Void)?
        var onCopyNote: (() -> Void)?
        private var focusTask: Task<Void, Never>?
        private var hasAttachments = false
        private var lastAttachmentLayoutWidth: CGFloat = 0

        func refreshAttachmentState(hasAttachments: Bool) {
            self.hasAttachments = hasAttachments
            if hasAttachments {
                lastAttachmentLayoutWidth = imageWidth
            } else {
                lastAttachmentLayoutWidth = 0
            }
        }

        var imageWidth: CGFloat {
            max(1, bounds.width - textContainerInset.width * 2 - (textContainer?.lineFragmentPadding ?? 5) * 2)
        }

        override func paste(_ sender: Any?) {
            guard isEditable else { return }
            do {
                if let content = try clipboard.read() {
                    guard content.images.isEmpty || supportsImages else { throw RoomNotesWire.Failure("Update the Host Mac to use images in notes.") }
                    insertText(RoomNoteRichText.attributed(content, width: imageWidth), replacementRange: selectedRange())
                    typingAttributes = RoomNoteRichText.textAttributes
                } else {
                    pasteAsPlainText(sender)
                }
            } catch { onError?(error.localizedDescription) }
        }

        override func copy(_: Any?) {
            let selection = selectedRange()
            if selection.length > 0 {
                let copiedFullNote = selection.location == 0 && selection.length == attributedString().length
                if copySelection(), copiedFullNote {
                    onCopyNote?()
                }
            } else if copyWholeNote() {
                onCopyNote?()
            }
        }

        override func cut(_: Any?) {
            guard isEditable, copySelection() else { return }
            insertText("", replacementRange: selectedRange())
        }

        private func copySelection() -> Bool {
            guard selectedRange().length > 0 else { return false }
            do {
                try clipboard.write(RoomNoteRichText.content(attributedString().attributedSubstring(from: selectedRange())))
                return true
            } catch { onError?(error.localizedDescription)
                return false
            }
        }

        private func copyWholeNote() -> Bool {
            guard attributedString().length > 0 else { return false }
            do {
                let whole = try RoomNoteRichText.content(attributedString())
                guard !whole.isEmpty else { return false }
                try clipboard.write(whole)
                return true
            } catch { onError?(error.localizedDescription)
                return false
            }
        }

        override func validateUserInterfaceItem(_ item: any NSValidatedUserInterfaceItem) -> Bool {
            if item.action == #selector(paste(_:)), isEditable, clipboard.hasContent() {
                return true
            }
            if item.action == #selector(copy(_:)), attributedString().length > 0 {
                return true
            }
            return super.validateUserInterfaceItem(item)
        }

        override func layout() {
            super.layout()
            guard hasAttachments, let textStorage else { return }
            let width = imageWidth
            let threshold: CGFloat = window?.inLiveResize == true ? 16 : 1
            guard abs(width - lastAttachmentLayoutWidth) >= threshold else { return }
            lastAttachmentLayoutWidth = width
            if RoomNoteRichText.resizeAttachments(textStorage, width: width) {
                layoutManager?.invalidateLayout(forCharacterRange: .init(location: 0, length: textStorage.length), actualCharacterRange: nil)
            }
        }

        override func viewDidEndLiveResize() {
            super.viewDidEndLiveResize()
            guard hasAttachments, let textStorage else { return }
            let width = imageWidth
            guard abs(width - lastAttachmentLayoutWidth) >= 1 else { return }
            lastAttachmentLayoutWidth = width
            if RoomNoteRichText.resizeAttachments(textStorage, width: width) {
                layoutManager?.invalidateLayout(forCharacterRange: .init(location: 0, length: textStorage.length), actualCharacterRange: nil)
            }
        }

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
                } else {
                    setSelectedRange(.init(location: attributedString().length, length: 0))
                }
            }
        }

        override func cancelOperation(_: Any?) {
            onEscape?()
        }
    }
#else
    import UIKit

    struct AgentNoteTextEditor: UIViewRepresentable {
        @Environment(\.isEnabled) private var isEnabled
        @Binding var content: RoomNoteContent
        let selectAll: Bool
        let supportsImages: Bool
        let onError: (String) -> Void
        let onEscape: () -> Void
        var onCopyNote: (() -> Void)?

        func makeUIView(context: Context) -> AgentNoteNativeTextView {
            let editor = AgentNoteNativeTextView()
            editor.selectOnFocus = selectAll
            editor.supportsImages = supportsImages
            editor.onError = onError
            editor.onCopyNote = onCopyNote
            editor.backgroundColor = .clear
            editor.isScrollEnabled = true
            editor.alwaysBounceVertical = true
            editor.keyboardDismissMode = .interactive
            editor.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
            editor.font = .preferredFont(forTextStyle: .body)
            editor.adjustsFontForContentSizeCategory = true
            editor.textContainerInset = .init(top: 12, left: 10, bottom: 12, right: 10)
            editor.attributedText = RoomNoteRichText.attributed(content)
            editor.refreshAttachmentState(hasAttachments: !content.images.isEmpty, fittedWidth: nil)
            context.coordinator.lastSyncedContent = content
            editor.typingAttributes = RoomNoteRichText.textAttributes
            editor.delegate = context.coordinator
            editor.updateEditable(isEnabled)
            return editor
        }

        func sizeThatFits(_ proposal: ProposedViewSize, uiView _: AgentNoteNativeTextView, context _: Context) -> CGSize? {
            guard let width = proposal.width, let height = proposal.height, width.isFinite, height.isFinite else { return nil }
            // Long text grows the scroll content, not the editor's viewport.
            return .init(width: width, height: height)
        }

        func updateUIView(_ editor: AgentNoteNativeTextView, context: Context) {
            context.coordinator.parent = self
            editor.updateEditable(isEnabled)
            if context.coordinator.lastSyncedContent != content, editor.markedTextRange == nil {
                if (try? RoomNoteRichText.content(editor.attributedText)) != content {
                    let hasWidth = editor.bounds.width > 0
                    let width = hasWidth ? editor.imageWidth : 600
                    editor.attributedText = RoomNoteRichText.attributed(content, width: width)
                    editor.refreshAttachmentState(hasAttachments: !content.images.isEmpty, fittedWidth: hasWidth ? width : nil)
                }
                context.coordinator.lastSyncedContent = content
            }
            editor.supportsImages = supportsImages
            editor.onError = onError
            editor.onCopyNote = onCopyNote
        }

        static func dismantleUIView(_ editor: AgentNoteNativeTextView, coordinator _: Coordinator) {
            editor.cancelPendingTasks()
        }

        func makeCoordinator() -> Coordinator {
            Coordinator(self)
        }

        final class Coordinator: NSObject, UITextViewDelegate {
            var parent: AgentNoteTextEditor
            var lastSyncedContent: RoomNoteContent
            init(_ parent: AgentNoteTextEditor) {
                self.parent = parent
                self.lastSyncedContent = parent.content
            }

            func textView(_ textView: UITextView, shouldChangeTextIn _: NSRange, replacementText _: String) -> Bool {
                guard let editor = textView as? AgentNoteNativeTextView else { return true }
                return editor.requestedEditable
            }

            func textViewDidChange(_ editor: UITextView) {
                do {
                    let parsed = try RoomNoteRichText.content(editor.attributedText)
                    lastSyncedContent = parsed
                    if let native = editor as? AgentNoteNativeTextView {
                        native.syncAttachmentsAfterEdit(hasAttachments: !parsed.images.isEmpty)
                    }
                    parent.content = parsed
                } catch {
                    let native = editor as? AgentNoteNativeTextView
                    let hasWidth = (native?.bounds.width ?? 0) > 0
                    let width = hasWidth ? (native?.imageWidth ?? 600) : 600
                    editor.attributedText = RoomNoteRichText.attributed(parent.content, width: width)
                    native?.refreshAttachmentState(hasAttachments: !parent.content.images.isEmpty, fittedWidth: hasWidth ? width : nil)
                    lastSyncedContent = parent.content
                    parent.onError(error.localizedDescription)
                }
            }
        }
    }

    final class AgentNoteNativeTextView: UITextView, UIGestureRecognizerDelegate {
        @Dependency(RoomNoteClipboardClient.self) private var clipboard
        var selectOnFocus = false
        var supportsImages = true
        var onError: ((String) -> Void)?
        var onCopyNote: (() -> Void)?
        private(set) var requestedEditable = true
        private(set) var suppressesSoftwareKeyboard = false
        private(set) var attachmentResizePassCount = 0
        private(set) var maxObservedLayoutDepth = 0
        private var activeLayoutDepth = 0
        private var hasAttachments = false
        private var lastAttachmentLayoutWidth: CGFloat?
        private var suppressedKeyboardInputView: UIView?
        private var focusTask: Task<Void, Never>?
        private var editabilityTask: Task<Void, Never>?
        private lazy var keyboardRevealTapRecognizer: UITapGestureRecognizer = {
            let recognizer = UITapGestureRecognizer(target: self, action: #selector(handleTapToRevealKeyboard(_:)))
            recognizer.cancelsTouchesInView = false
            recognizer.delaysTouchesBegan = false
            recognizer.delaysTouchesEnded = false
            recognizer.delegate = self
            recognizer.isEnabled = false
            return recognizer
        }()

        override init(frame: CGRect, textContainer: NSTextContainer?) {
            super.init(frame: frame, textContainer: textContainer)
            addGestureRecognizer(keyboardRevealTapRecognizer)
        }

        @available(*, unavailable)
        required init?(coder _: NSCoder) {
            fatalError("init(coder:) has not been implemented")
        }

        override var attributedText: NSAttributedString! {
            didSet {
                hasAttachments = textStorage.containsAttachments(in: NSRange(location: 0, length: textStorage.length))
                lastAttachmentLayoutWidth = nil
            }
        }

        var imageWidth: CGFloat {
            max(1, bounds.width - textContainerInset.left - textContainerInset.right - textContainer.lineFragmentPadding * 2)
        }

        func refreshAttachmentState(hasAttachments: Bool, fittedWidth: CGFloat?) {
            self.hasAttachments = hasAttachments
            lastAttachmentLayoutWidth = hasAttachments ? fittedWidth : nil
        }

        func syncAttachmentsAfterEdit(hasAttachments: Bool) {
            self.hasAttachments = hasAttachments
            if !hasAttachments {
                lastAttachmentLayoutWidth = nil
            } else if bounds.width <= 0 {
                lastAttachmentLayoutWidth = nil
            }
        }

        func revealSoftwareKeyboard() {
            let hasSuppressedView = suppressedKeyboardInputView != nil && inputView === suppressedKeyboardInputView
            guard suppressesSoftwareKeyboard || hasSuppressedView else { return }
            suppressesSoftwareKeyboard = false
            keyboardRevealTapRecognizer.isEnabled = false
            if hasSuppressedView {
                inputView = nil
                if isFirstResponder {
                    reloadInputViews()
                }
            }
        }

        private func suppressSoftwareKeyboardForInitialSelection() {
            let emptyInputView = suppressedKeyboardInputView ?? UIView(frame: .zero)
            suppressedKeyboardInputView = emptyInputView
            suppressesSoftwareKeyboard = true
            inputView = emptyInputView
            keyboardRevealTapRecognizer.isEnabled = true
        }

        private func clearSuppressedSoftwareKeyboardWithoutReload() {
            suppressesSoftwareKeyboard = false
            keyboardRevealTapRecognizer.isEnabled = false
            if let suppressedKeyboardInputView, inputView === suppressedKeyboardInputView {
                inputView = nil
            }
        }

        @objc
        private func handleTapToRevealKeyboard(_ recognizer: UITapGestureRecognizer) {
            guard recognizer.state == .ended, suppressesSoftwareKeyboard, requestedEditable, isEditable else { return }
            let point = recognizer.location(in: self)
            if
                selectedRange == NSRange(location: 0, length: attributedText.length),
                let position = closestPosition(to: point) {
                let offset = offset(from: beginningOfDocument, to: position)
                selectedRange = NSRange(location: offset, length: 0)
            }
            revealSoftwareKeyboard()
        }

        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldRecognizeSimultaneouslyWith _: UIGestureRecognizer
        ) -> Bool {
            gestureRecognizer === keyboardRevealTapRecognizer
        }

        override func resignFirstResponder() -> Bool {
            let accepted = super.resignFirstResponder()
            if accepted {
                clearSuppressedSoftwareKeyboardWithoutReload()
            }
            return accepted
        }

        func updateEditable(_ editable: Bool) {
            requestedEditable = editable
            if editable {
                editabilityTask?.cancel()
                editabilityTask = nil
                if !isEditable {
                    isEditable = true
                }
                return
            }
            focusTask?.cancel()
            focusTask = nil
            guard isEditable else {
                editabilityTask?.cancel()
                editabilityTask = nil
                return
            }
            if !isFirstResponder, window == nil {
                editabilityTask?.cancel()
                editabilityTask = nil
                isEditable = false
                return
            }
            guard editabilityTask == nil else { return }
            // Defer disabling a mounted UITextView out of SwiftUI's updateUIView pass:
            // setEditable(false) synchronously resigns first responder, which queries
            // _UIHostingView.canBecomeFirstResponder and re-enters AttributeGraph.
            editabilityTask = Task { @MainActor [weak self] in
                await Task.yield()
                guard !Task.isCancelled, let self else { return }
                editabilityTask = nil
                guard !requestedEditable else { return }
                if isFirstResponder {
                    _ = resignFirstResponder()
                }
                if isEditable {
                    isEditable = false
                }
            }
        }

        func cancelPendingTasks() {
            focusTask?.cancel()
            focusTask = nil
            editabilityTask?.cancel()
            editabilityTask = nil
        }

        override func paste(_ sender: Any?) {
            guard requestedEditable, isEditable else { return }
            do {
                if let content = try clipboard.read() {
                    guard content.images.isEmpty || supportsImages else { throw RoomNotesWire.Failure("Update the Host Mac to use images in notes.") }
                    try replace(content, range: selectedRange)
                } else {
                    super.paste(sender)
                }
            } catch { onError?(error.localizedDescription) }
        }

        override func copy(_: Any?) {
            let selection = selectedRange
            if selection.length > 0 {
                let copiedFullNote = selection.location == 0 && selection.length == attributedText.length
                if copySelection(), copiedFullNote {
                    onCopyNote?()
                }
            } else if copyWholeNote() {
                onCopyNote?()
            }
        }

        override func cut(_: Any?) {
            guard requestedEditable, isEditable, copySelection() else { return }
            do { try replace(.init(), range: selectedRange) }
            catch { onError?(error.localizedDescription) }
        }

        private func copySelection() -> Bool {
            guard selectedRange.length > 0 else { return false }
            do {
                try clipboard.write(RoomNoteRichText.content(attributedText.attributedSubstring(from: selectedRange)))
                return true
            } catch { onError?(error.localizedDescription)
                return false
            }
        }

        private func copyWholeNote() -> Bool {
            guard attributedText.length > 0 else { return false }
            do {
                let whole = try RoomNoteRichText.content(attributedText)
                guard !whole.isEmpty else { return false }
                try clipboard.write(whole)
                return true
            } catch { onError?(error.localizedDescription)
                return false
            }
        }

        private func replace(_ content: RoomNoteContent, range: NSRange, selection: NSRange? = nil) throws {
            let previous = try RoomNoteRichText.content(attributedText.attributedSubstring(from: range))
            let oldSelection = selectedRange
            let hadAttachments = hasAttachments
            let hasWidth = bounds.width > 0
            let width = hasWidth ? imageWidth : 600
            let value = RoomNoteRichText.attributed(content, width: width)
            let inserted = NSRange(location: range.location, length: value.length)
            undoManager?.registerUndo(withTarget: self) { editor in
                MainActor.assumeIsolated {
                    do { try editor.replace(previous, range: inserted, selection: oldSelection) }
                    catch { editor.onError?(error.localizedDescription) }
                }
            }
            textStorage.replaceCharacters(in: range, with: value)
            let containsAttachments = textStorage.containsAttachments(in: NSRange(location: 0, length: textStorage.length))
            let existingFitted = !hadAttachments || lastAttachmentLayoutWidth.map { abs($0 - width) < 1 } == true
            refreshAttachmentState(
                hasAttachments: containsAttachments,
                fittedWidth: hasWidth && existingFitted ? width : nil
            )
            selectedRange = selection ?? .init(location: inserted.location + inserted.length, length: 0)
            typingAttributes = RoomNoteRichText.textAttributes
            delegate?.textViewDidChange?(self)
        }

        override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
            if !requestedEditable, action == #selector(paste(_:)) || action == #selector(cut(_:)) {
                return false
            }
            if action == #selector(paste(_:)), requestedEditable, isEditable, clipboard.hasContent() {
                return true
            }
            if action == #selector(copy(_:)), attributedText.length > 0 {
                return true
            }
            return super.canPerformAction(action, withSender: sender)
        }

        override func layoutSubviews() {
            activeLayoutDepth += 1
            maxObservedLayoutDepth = max(maxObservedLayoutDepth, activeLayoutDepth)
            defer { activeLayoutDepth -= 1 }
            super.layoutSubviews()
            guard hasAttachments, bounds.width > 0 else { return }
            let width = imageWidth
            if let lastWidth = lastAttachmentLayoutWidth, abs(width - lastWidth) < 1 {
                return
            }
            lastAttachmentLayoutWidth = width
            attachmentResizePassCount += 1
            if RoomNoteRichText.resizeAttachments(textStorage, width: width) {
                invalidateAttachmentLayout()
            }
        }

        private func invalidateAttachmentLayout() {
            if let textLayoutManager {
                textLayoutManager.invalidateLayout(for: textLayoutManager.documentRange)
            } else {
                layoutManager.invalidateLayout(
                    forCharacterRange: .init(location: 0, length: textStorage.length),
                    actualCharacterRange: nil
                )
            }
        }

        override func scrollRangeToVisible(_ range: NSRange) {
            guard
                hasAttachments,
                !suppressesSoftwareKeyboard,
                activeLayoutDepth == 0,
                bounds.width > 0,
                let textLayoutManager,
                let contentManager = textLayoutManager.textContentManager
            else {
                super.scrollRangeToVisible(range)
                return
            }
            let targetEndOffset = min(max(0, range.location + range.length), textStorage.length)
            if
                let endLocation = contentManager.location(
                    contentManager.documentRange.location,
                    offsetBy: targetEndOffset
                ),
                let prefixRange = NSTextRange(location: contentManager.documentRange.location, end: endLocation) {
                textLayoutManager.ensureLayout(for: prefixRange)
                layoutIfNeeded()
            }
            super.scrollRangeToVisible(range)
            if
                bounds.height > 0,
                range.length == 0,
                let targetPosition = position(from: beginningOfDocument, offset: targetEndOffset),
                !caretRect(for: targetPosition).intersects(bounds) {
                layoutIfNeeded()
                super.scrollRangeToVisible(range)
            }
        }

        private func scrollToTopIfNotInteracting() {
            guard !isDragging, !isTracking, !isDecelerating else { return }
            let top = CGPoint(x: -adjustedContentInset.left, y: -adjustedContentInset.top)
            if abs(contentOffset.y - top.y) > 0.5 || abs(contentOffset.x - top.x) > 0.5 {
                setContentOffset(top, animated: false)
            }
        }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            focusTask?.cancel()
            focusTask = nil
            guard window != nil, requestedEditable else { return }
            focusTask = Task { @MainActor [weak self] in
                await Task.yield()
                guard !Task.isCancelled, let self, window != nil, requestedEditable, isEditable else { return }
                focusTask = nil
                if selectOnFocus, attributedText.length > 0 {
                    suppressSoftwareKeyboardForInitialSelection()
                    becomeFirstResponder()
                    selectAll(nil)
                    scrollToTopIfNotInteracting()
                    await Task.yield()
                    guard !Task.isCancelled, window != nil, suppressesSoftwareKeyboard else { return }
                    scrollToTopIfNotInteracting()
                } else {
                    revealSoftwareKeyboard()
                    becomeFirstResponder()
                    selectedRange = .init(location: attributedText.length, length: 0)
                }
            }
        }
    }
#endif
