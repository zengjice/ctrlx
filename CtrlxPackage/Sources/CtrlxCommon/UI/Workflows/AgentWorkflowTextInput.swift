import Dependencies
import SwiftUI
import UniformTypeIdentifiers

#if os(macOS)
    import AppKit

    @MainActor
    struct AgentWorkflowTextInput: NSViewRepresentable {
        let title: String
        @Binding var text: String
        let isEditable: Bool
        let receive: ([AgentWorkflowImageSource]) -> Void
        var pasteError: (String) -> Void = { _ in }
        var onCompositionChange: (Bool) -> Void = { _ in }
        var isVisible = true
        var focusRequestToken = 0
        var onFocusConsumed: (Int) -> Void = { _ in }

        func makeNSView(context: Context) -> NSScrollView {
            let scroll = NSScrollView()
            scroll.drawsBackground = false
            scroll.hasVerticalScroller = true
            scroll.autohidesScrollers = true
            let view = TextView()
            view.isRichText = false
            view.allowsUndo = true
            view.drawsBackground = false
            view.font = .preferredFont(forTextStyle: .body)
            view.textColor = .labelColor
            view.textContainerInset = NSSize(width: 0, height: 8)
            view.isVerticallyResizable = true
            view.isHorizontallyResizable = false
            view.autoresizingMask = [.width]
            view.textContainer?.widthTracksTextView = true
            view.textContainer?.lineFragmentPadding = 0
            view.delegate = context.coordinator
            scroll.documentView = view
            return scroll
        }

        func updateNSView(_ scroll: NSScrollView, context: Context) {
            guard let view = scroll.documentView as? TextView else { return }
            context.coordinator.parent = self
            if view.string != text, !view.hasMarkedText() {
                view.string = text
            }
            view.isEditable = isEditable
            view.isSelectable = true
            view.receive = receive
            view.pasteError = pasteError
            view.onCompositionChange = onCompositionChange
            view.setAccessibilityLabel(title)
            if focusRequestToken > context.coordinator.lastAppliedFocusToken, isEditable, isVisible {
                let targetToken = focusRequestToken
                let onFocusConsumed = onFocusConsumed
                if let window = view.window {
                    context.coordinator.lastAppliedFocusToken = targetToken
                    window.makeFirstResponder(view)
                    Task { @MainActor in onFocusConsumed(targetToken) }
                } else {
                    let coordinator = context.coordinator
                    Task { @MainActor [weak view, weak coordinator] in
                        guard
                            let view, let coordinator,
                            coordinator.parent.isVisible,
                            coordinator.parent.focusRequestToken == targetToken,
                            view.isEditable,
                            targetToken > coordinator.lastAppliedFocusToken else { return }
                        if let window = view.window {
                            coordinator.lastAppliedFocusToken = targetToken
                            window.makeFirstResponder(view)
                            coordinator.parent.onFocusConsumed(targetToken)
                        }
                    }
                }
            }
        }

        func sizeThatFits(_ proposal: ProposedViewSize, nsView scroll: NSScrollView, context: Context) -> CGSize? {
            guard let view = scroll.documentView as? TextView, let container = view.textContainer, let layout = view.layoutManager else { return nil }
            let width = proposal.width ?? 320
            view.setFrameSize(NSSize(width: width, height: view.frame.height))
            container.containerSize = NSSize(width: width, height: .greatestFiniteMagnitude)
            layout.ensureLayout(for: container)
            let line = layout.defaultLineHeight(for: view.font ?? .systemFont(ofSize: NSFont.systemFontSize))
            let height = layout.usedRect(for: container).height + 16
            let visibleHeight = min(max(height, line * 3 + 16), line * 12 + 16)
            view.minSize = NSSize(width: 0, height: visibleHeight)
            view.setFrameSize(NSSize(width: width, height: max(height, visibleHeight)))
            return CGSize(width: width, height: visibleHeight)
        }

        func makeCoordinator() -> Coordinator {
            Coordinator(self)
        }

        final class Coordinator: NSObject, NSTextViewDelegate {
            var parent: AgentWorkflowTextInput
            var lastAppliedFocusToken = 0
            init(_ parent: AgentWorkflowTextInput) {
                self.parent = parent
            }

            func textDidChange(_ notification: Notification) {
                guard let view = notification.object as? NSTextView else { return }
                (view as? TextView)?.notifyCompositionIfNeeded()
                parent.text = view.string
            }

            func textDidEndEditing(_ notification: Notification) {
                guard let view = notification.object as? TextView else { return }
                view.notifyCompositionIfNeeded()
            }
        }

        final class TextView: NSTextView {
            var receive: (([AgentWorkflowImageSource]) -> Void)?
            var pasteError: ((String) -> Void)?
            var onCompositionChange: ((Bool) -> Void)?
            private var reportedComposing = false
            @Dependency(ClipboardClient.self) private var clipboard

            func notifyCompositionIfNeeded() {
                let composing = hasMarkedText()
                guard composing != reportedComposing else { return }
                reportedComposing = composing
                onCompositionChange?(composing)
            }

            override func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
                super.setMarkedText(string, selectedRange: selectedRange, replacementRange: replacementRange)
                notifyCompositionIfNeeded()
            }

            override func unmarkText() {
                super.unmarkText()
                notifyCompositionIfNeeded()
            }

            override func resignFirstResponder() -> Bool {
                let accepted = super.resignFirstResponder()
                notifyCompositionIfNeeded()
                return accepted
            }

            override func paste(_ sender: Any?) {
                guard isEditable else { return }
                do {
                    if let note = try clipboard.imageNoteContent() {
                        insertText(note.plainText, replacementRange: selectedRange())
                        receive?(note.images.map { .image(.init(data: $0.data, format: $0.format == .png ? .png : .jpeg)) })
                        return
                    }
                } catch {
                    pasteError?(error.localizedDescription)
                    return
                }
                let files = NSPasteboard.general.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
                if !files.isEmpty {
                    receive?(files.map(AgentWorkflowImageSource.file))
                } else if let image = clipboard.getImage() {
                    receive?([.image(image)])
                } else {
                    super.paste(sender)
                }
            }

            override func validateUserInterfaceItem(_ item: any NSValidatedUserInterfaceItem) -> Bool {
                if
                    item.action == #selector(paste(_:)), isEditable,
                    clipboard.hasImage() || clipboard.hasDataTypes([RoomNoteClipboardClient.contentType, UTType.flatRTFD.identifier]) || NSPasteboard.general.canReadObject(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) {
                    return true
                }
                return super.validateUserInterfaceItem(item)
            }
        }
    }
#else
    import UIKit

    /// UIKit handles image Paste from both the edit menu and external keyboards
    /// on iOS 18; SwiftUI's onPasteCommand is unavailable there.
    @MainActor
    struct AgentWorkflowTextInput: UIViewRepresentable {
        let title: String
        @Binding var text: String
        let isEditable: Bool
        let receive: ([AgentWorkflowImageSource]) -> Void
        var pasteError: (String) -> Void = { _ in }
        var lines = 3...12
        var accessibilityID: String?
        var onFocus: () -> Void = { }
        var onBlur: () -> Void = { }
        var onCompositionChange: (Bool) -> Void = { _ in }
        var isVisible = true
        var includesImageMarkers = true
        var verticalInset: CGFloat?
        var focusRequestToken = 0
        var onFocusConsumed: (Int) -> Void = { _ in }

        func makeUIView(context: Context) -> TextView {
            let view = TextView()
            view.font = .preferredFont(forTextStyle: .body)
            view.adjustsFontForContentSizeCategory = true
            view.backgroundColor = .clear
            view.textColor = .label
            view.isScrollEnabled = true
            view.clipsToBounds = true
            view.textContainer.lineFragmentPadding = 0
            if let verticalInset {
                view.textContainerInset = .init(top: verticalInset, left: 0, bottom: verticalInset, right: 0)
            }
            view.delegate = context.coordinator
            view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            view.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
            view.updateInteraction(isVisible: isVisible, isEditable: isEditable)
            return view
        }

        func updateUIView(_ view: TextView, context: Context) {
            context.coordinator.parent = self
            if view.text != text, view.markedTextRange == nil {
                view.undoManager?.removeAllActions()
                view.text = text
                view.invalidateIntrinsicContentSize()
            }
            view.accessibilityLabel = title
            view.accessibilityIdentifier = accessibilityID
            view.updateInteraction(isVisible: isVisible, isEditable: isEditable)
            view.isSelectable = true
            view.includesImageMarkers = includesImageMarkers
            view.receive = receive
            view.pasteError = pasteError
            view.onCompositionChange = onCompositionChange
            if focusRequestToken > context.coordinator.lastAppliedFocusToken, isEditable, isVisible {
                let targetToken = focusRequestToken
                let onFocusConsumed = onFocusConsumed
                if view.window != nil {
                    context.coordinator.lastAppliedFocusToken = targetToken
                    view.becomeFirstResponder()
                    Task { @MainActor in onFocusConsumed(targetToken) }
                } else {
                    let coordinator = context.coordinator
                    Task { @MainActor [weak view, weak coordinator] in
                        guard
                            let view, let coordinator,
                            coordinator.parent.isVisible,
                            coordinator.parent.focusRequestToken == targetToken,
                            view.isEditable, view.acceptsEditing,
                            targetToken > coordinator.lastAppliedFocusToken else { return }
                        coordinator.lastAppliedFocusToken = targetToken
                        view.becomeFirstResponder()
                        coordinator.parent.onFocusConsumed(targetToken)
                    }
                }
            }
        }

        static func dismantleUIView(_ view: TextView, coordinator _: Coordinator) {
            view.cancelPendingInteraction()
        }

        func sizeThatFits(_ proposal: ProposedViewSize, uiView: TextView, context: Context) -> CGSize? {
            let width = max(1, proposal.width.flatMap { $0.isFinite ? $0 : nil } ?? 320)
            let font = uiView.font ?? .preferredFont(forTextStyle: .body)
            let line = font.lineHeight
            let insets = uiView.textContainerInset.top + uiView.textContainerInset.bottom
            let textWidth = max(1, width - uiView.textContainerInset.left - uiView.textContainerInset.right - uiView.textContainer.lineFragmentPadding * 2)
            // Read the binding so SwiftUI invalidates its sizing cache as the draft
            // changes, without measuring against the live scroll view's old bounds.
            let content = text.isEmpty || text.last?.isNewline == true ? text + " " : text
            let measured = (content as NSString).boundingRect(with: .init(width: textWidth, height: .greatestFiniteMagnitude), options: [.usesLineFragmentOrigin, .usesFontLeading], attributes: [.font: font], context: nil).height + insets
            let minimum = ceil(line * CGFloat(lines.lowerBound) + insets)
            let maximum = ceil(line * CGFloat(lines.upperBound) + insets)
            // The keyboard or surrounding controls can leave less than six lines.
            // Keep that viewport bounded and let UITextView scroll its content.
            let available = proposal.height.flatMap { $0.isFinite ? max(minimum, $0) : nil } ?? maximum
            return CGSize(width: width, height: min(max(ceil(measured), minimum), maximum, available))
        }

        func makeCoordinator() -> Coordinator {
            Coordinator(self)
        }

        final class Coordinator: NSObject, UITextViewDelegate {
            var parent: AgentWorkflowTextInput
            var lastAppliedFocusToken = 0
            init(_ parent: AgentWorkflowTextInput) {
                self.parent = parent
            }

            func textView(_ textView: UITextView, shouldChangeTextIn _: NSRange, replacementText _: String) -> Bool {
                guard let input = textView as? TextView else { return true }
                return input.acceptsEditing
            }

            func textViewDidBeginEditing(_ textView: UITextView) {
                parent.onFocus()
            }

            func textViewDidEndEditing(_ textView: UITextView) {
                (textView as? TextView)?.notifyCompositionIfNeeded()
                parent.onBlur()
            }

            func textViewDidChange(_ textView: UITextView) {
                (textView as? TextView)?.notifyCompositionIfNeeded()
                parent.text = textView.text
                textView.invalidateIntrinsicContentSize()
            }
        }

        final class TextView: UITextView {
            var includesImageMarkers = true
            var receive: (([AgentWorkflowImageSource]) -> Void)?
            var pasteError: ((String) -> Void)?
            var onCompositionChange: ((Bool) -> Void)?
            private(set) var requestedEditable = true
            private(set) var requestedVisible = true
            private var interactionTask: Task<Void, Never>?
            private var reportedComposing = false
            @Dependency(ClipboardClient.self) private var clipboard

            var acceptsEditing: Bool {
                requestedVisible && requestedEditable
            }

            func updateInteraction(isVisible: Bool, isEditable editable: Bool) {
                requestedVisible = isVisible
                requestedEditable = editable
                if editable, !isEditable {
                    isEditable = true
                }
                let needsResign = (!isVisible || !editable) && isFirstResponder
                let needsDisable = !editable && isEditable
                guard needsResign || needsDisable else {
                    interactionTask?.cancel()
                    interactionTask = nil
                    return
                }
                if !needsResign, window == nil {
                    interactionTask?.cancel()
                    interactionTask = nil
                    isEditable = false
                    return
                }
                guard interactionTask == nil else { return }
                // Defer resignFirstResponder / setEditable(false) out of updateUIView so
                // UIKit cannot re-enter SwiftUI's active AttributeGraph transaction.
                interactionTask = Task { @MainActor [weak self] in
                    await Task.yield()
                    guard !Task.isCancelled, let self else { return }
                    interactionTask = nil
                    if !requestedVisible || !requestedEditable, isFirstResponder {
                        _ = resignFirstResponder()
                    }
                    if !requestedEditable, isEditable {
                        isEditable = false
                    }
                }
            }

            func cancelPendingInteraction() {
                interactionTask?.cancel()
                interactionTask = nil
            }

            func notifyCompositionIfNeeded() {
                let composing = markedTextRange != nil
                guard composing != reportedComposing else { return }
                reportedComposing = composing
                onCompositionChange?(composing)
            }

            override func setMarkedText(_ markedText: String?, selectedRange: NSRange) {
                super.setMarkedText(markedText, selectedRange: selectedRange)
                notifyCompositionIfNeeded()
            }

            override func unmarkText() {
                super.unmarkText()
                notifyCompositionIfNeeded()
            }

            override func resignFirstResponder() -> Bool {
                let accepted = super.resignFirstResponder()
                notifyCompositionIfNeeded()
                return accepted
            }

            override func paste(_ sender: Any?) {
                guard acceptsEditing, isEditable else { return }
                do {
                    if let note = try clipboard.imageNoteContent() {
                        let content = includesImageMarkers ? note.plainText : note.blocks.compactMap {
                            if case let .text(value) = $0 {
                                value
                            } else {
                                nil
                            }
                        }.joined()
                        insertText(content)
                        receive?(note.images.map { .image(.init(data: $0.data, format: $0.format == .png ? .png : .jpeg)) })
                        return
                    }
                } catch {
                    pasteError?(error.localizedDescription)
                    return
                }
                let images = AgentWorkflowImageSource.providers(UIPasteboard.general.itemProviders)
                if !images.isEmpty {
                    receive?(images)
                } else {
                    super.paste(sender)
                }
            }

            override func cut(_ sender: Any?) {
                guard acceptsEditing, isEditable else { return }
                super.cut(sender)
            }

            override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
                if !acceptsEditing, action == #selector(paste(_:)) || action == #selector(cut(_:)) {
                    return false
                }
                if action == #selector(paste(_:)), isEditable, UIPasteboard.general.hasImages || UIPasteboard.general.hasURLs || clipboard.hasDataTypes([RoomNoteClipboardClient.contentType, UTType.flatRTFD.identifier]) {
                    return true
                }
                return super.canPerformAction(action, withSender: sender)
            }
        }
    }
#endif
