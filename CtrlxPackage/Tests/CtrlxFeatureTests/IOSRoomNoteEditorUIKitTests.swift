#if os(iOS)
    import CtrlxNetworking
    import Dependencies
    import SwiftUI
    import Testing
    import UIKit
    @testable import CtrlxCommon
    @testable import CtrlxCore

    @MainActor @Suite(.serialized)
    struct IOSRoomNoteEditorUIKitTests {
        private func makePNG(width: Int, height: Int, color: UIColor) throws -> Data {
            let format = UIGraphicsImageRendererFormat()
            format.scale = 1
            let image = UIGraphicsImageRenderer(size: CGSize(width: width, height: height), format: format).image { ctx in
                color.setFill()
                ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
            }
            return try #require(image.pngData())
        }

        private func makePortraitNote(imageCount: Int) throws -> RoomNoteContent {
            let colors: [UIColor] = [.systemBlue, .systemGreen, .systemOrange, .systemPurple, .systemRed, .systemTeal]
            var blocks: [RoomNoteContent.Block] = [.text("BEGIN Hello 中文\n")]
            for i in 0..<imageCount {
                let data = try makePNG(width: 900, height: 1_600, color: colors[i % colors.count])
                blocks.append(.image(RoomNoteImage(data: data, format: .png)))
                blocks.append(.text(i == imageCount - 1 ? "\nEND" : "\nCaption \(i + 1)\n"))
            }
            return RoomNoteContent(blocks: blocks)
        }

        private func attachmentBounds(in text: NSAttributedString) -> [CGRect] {
            var rects: [CGRect] = []
            text.enumerateAttribute(.attachment, in: NSRange(location: 0, length: text.length)) { value, _, _ in
                if let attachment = value as? NSTextAttachment {
                    rects.append(attachment.bounds)
                }
            }
            return rects
        }

        private func findEditor(in view: UIView) -> AgentNoteNativeTextView? {
            if let editor = view as? AgentNoteNativeTextView {
                return editor
            }
            return view.subviews.compactMap { findEditor(in: $0) }.first
        }

        private func wait(
            _ failure: @autoclosure () -> String = "Timed out waiting for Note UIKit state",
            _ predicate: () -> Bool
        ) async throws {
            for _ in 0..<200 {
                if predicate() {
                    return
                }
                try await Task.sleep(for: .milliseconds(20))
            }
            throw RoomNotesWire.Failure(failure())
        }

        private func makeWindow() -> (window: UIWindow, previousKeyWindow: UIWindow?, hasScene: Bool) {
            if let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first {
                return (UIWindow(windowScene: scene), scene.keyWindow, true)
            }
            return (UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844)), nil, false)
        }

        /// TC4 & TC13: Mounting D2/D3 resizes attachments inside TextKit 2 without
        /// falling back to TextKit 1, without re-entrant layoutSubviews, without
        /// contentSize collapse, without redundant resize passes at equal width,
        /// and adapts cleanly on rotation.
        @Test("Image notes stay on TextKit 2 across initial layout, repeated layouts, and rotation", arguments: [1, 6])
        func textKit2PreservedAcrossLayoutAndRotation(imageCount: Int) async throws {
            let note = try makePortraitNote(imageCount: imageCount)
            let (window, previousWindow, _) = makeWindow()
            let controller = UIViewController()
            let editor = AgentNoteNativeTextView(frame: CGRect(x: 0, y: 0, width: 370, height: 640))
            editor.selectOnFocus = true
            editor.isScrollEnabled = true
            editor.textContainerInset = UIEdgeInsets(top: 12, left: 10, bottom: 12, right: 10)
            editor.attributedText = RoomNoteRichText.attributed(note)
            controller.view.addSubview(editor)
            window.rootViewController = controller
            window.makeKeyAndVisible()
            defer {
                editor.cancelPendingTasks()
                window.endEditing(true)
                window.isHidden = true
                window.rootViewController = nil
                previousWindow?.makeKeyAndVisible()
            }

            editor.setNeedsLayout()
            editor.layoutIfNeeded()
            try await wait("Editor did not focus and select all") {
                editor.isFirstResponder && editor.selectedRange == NSRange(location: 0, length: editor.attributedText.length)
            }
            await Task.yield()

            // TC4: Pure TextKit 2, no layout re-entry, no contentSize collapse, aspect ratio preserved.
            #expect(editor.textLayoutManager != nil)
            #expect(editor.maxObservedLayoutDepth == 1)
            #expect(editor.contentSize.height >= 400)
            #expect(editor.suppressesSoftwareKeyboard)
            #expect(abs(editor.contentOffset.y + editor.adjustedContentInset.top) <= 1)

            let portraitRects = attachmentBounds(in: editor.attributedText)
            #expect(portraitRects.count == imageCount)
            let expectedPortraitW = editor.imageWidth
            for rect in portraitRects {
                #expect(abs(rect.width - expectedPortraitW) <= 1)
                let aspect = rect.height / rect.width
                #expect(abs(aspect - (CGFloat(1_600) / CGFloat(900))) < 0.05)
            }

            // TC13: Repeated layout at same width must NOT re-run attachment resizing.
            let passesAfterPortrait = editor.attachmentResizePassCount
            #expect(passesAfterPortrait == 1)
            editor.setNeedsLayout()
            editor.layoutIfNeeded()
            editor.setNeedsLayout()
            editor.layoutIfNeeded()
            #expect(editor.attachmentResizePassCount == passesAfterPortrait)

            // TC13: Rotation to landscape width re-fits attachments while staying on TextKit 2 and preserving selection.
            editor.revealSoftwareKeyboard()
            editor.selectedRange = NSRange(location: 6, length: 5)
            editor.frame = CGRect(x: 0, y: 0, width: 700, height: 340)
            editor.setNeedsLayout()
            editor.layoutIfNeeded()
            #expect(editor.textLayoutManager != nil)
            #expect(editor.attachmentResizePassCount == passesAfterPortrait + 1)
            #expect(editor.selectedRange == NSRange(location: 6, length: 5))
            #expect(editor.isEditable && editor.requestedEditable)
            let landscapeRects = attachmentBounds(in: editor.attributedText)
            for rect in landscapeRects {
                #expect(abs(rect.width - min(editor.imageWidth, 675)) <= 2)
            }
        }

        /// TC3 & TC10: Replacing selected word via paste supports undo & redo, preserves
        /// original image bytes and Unicode, and supports full/partial/empty copy and rich paste.
        @Test("Image note paste supports undo/redo, rich paste, and copy semantics")
        func imageNotePasteUndoRedoAndCopySemantics() async throws {
            let d2 = try makePortraitNote(imageCount: 1)
            let extraPNG = try makePNG(width: 240, height: 160, color: .systemPink)
            let c1 = RoomNoteContent(text: "PASTE-中文-123🙂")
            let c2 = RoomNoteContent(blocks: [
                .text("RICH-头 "),
                .image(RoomNoteImage(data: extraPNG, format: .png)),
                .text(" RICH-尾"),
            ])
            var clipboardPayload: RoomNoteContent? = c1
            var copied: RoomNoteContent?
            var copyNotified = 0
            var reportedError: String?

            try await withDependencies {
                $0[RoomNoteClipboardClient.self] = .init(
                    hasContent: { clipboardPayload != nil },
                    read: { clipboardPayload },
                    write: { copied = $0 }
                )
            } operation: {
                let (window, previousWindow, _) = makeWindow()
                let controller = UIViewController()
                let editor = AgentNoteNativeTextView(frame: CGRect(x: 0, y: 0, width: 370, height: 640))
                editor.selectOnFocus = true
                editor.supportsImages = true
                editor.onError = { reportedError = $0 }
                editor.onCopyNote = { copyNotified += 1 }
                editor.attributedText = RoomNoteRichText.attributed(d2)
                controller.view.addSubview(editor)
                window.rootViewController = controller
                window.makeKeyAndVisible()
                defer {
                    editor.cancelPendingTasks()
                    window.endEditing(true)
                    window.isHidden = true
                    window.rootViewController = nil
                    previousWindow?.makeKeyAndVisible()
                }
                editor.setNeedsLayout()
                editor.layoutIfNeeded()
                let fullLength = editor.attributedText.length
                try await wait("D2 did not focus with full selection") {
                    editor.isFirstResponder && editor.selectedRange == NSRange(location: 0, length: fullLength)
                }
                #expect(copied == nil)
                #expect(editor.textLayoutManager != nil)

                // TC10: Default full-selection copy copies whole note + triggers feedback.
                editor.copy(nil)
                #expect(copied == d2 && copyNotified == 1)

                // TC10: Empty-selection copy copies whole note + triggers feedback.
                copied = nil
                editor.selectedRange = NSRange(location: fullLength, length: 0)
                editor.copy(nil)
                #expect(copied == d2 && copyNotified == 2)

                // TC10: Partial-selection copy copies only selected range without whole-note feedback.
                copied = nil
                let helloRange = (editor.text as NSString).range(of: "Hello")
                #expect(helloRange.location != NSNotFound)
                editor.selectedRange = helloRange
                editor.copy(nil)
                #expect(copied == RoomNoteContent(text: "Hello") && copyNotified == 2)

                // TC3: Paste replaces "Hello", caret moves right after pasted text, undo/redo round-trips cleanly.
                editor.paste(nil)
                let afterPaste = try RoomNoteRichText.content(editor.attributedText)
                #expect(afterPaste.images == d2.images)
                #expect(afterPaste.plainText.contains("BEGIN PASTE-中文-123🙂 中文"))
                #expect(editor.selectedRange == NSRange(location: helloRange.location + ("PASTE-中文-123🙂" as NSString).length, length: 0))

                let undoManager = try #require(editor.undoManager)
                undoManager.undo()
                #expect(try RoomNoteRichText.content(editor.attributedText) == d2)
                undoManager.redo()
                #expect(try RoomNoteRichText.content(editor.attributedText) == afterPaste)

                // TC10: Rich paste (C2) inserts text + image + text preserving original image bytes.
                clipboardPayload = c2
                editor.selectedRange = NSRange(location: editor.attributedText.length, length: 0)
                editor.paste(nil)
                let afterRich = try RoomNoteRichText.content(editor.attributedText)
                #expect(afterRich.images.count == 2)
                #expect(afterRich.images[0] == d2.images[0])
                #expect(afterRich.images[1] == c2.images[0])
                #expect(afterRich.plainText.hasSuffix("RICH-尾"))
                #expect(editor.textLayoutManager != nil)

                // TC13: Host without image support rejects image paste and preserves draft.
                editor.supportsImages = false
                let beforeRejected = try RoomNoteRichText.content(editor.attributedText)
                editor.paste(nil)
                #expect(reportedError?.contains("Update the Host Mac") == true)
                #expect(try RoomNoteRichText.content(editor.attributedText) == beforeRejected)
            }
        }

        /// TC13: Repeated SwiftUI updateUIView calls during Chinese IME composition
        /// must not clear marked text, reset selection, or reset scroll position;
        /// once composition ends, external updates sync normally.
        @Test("Chinese IME composition survives repeated SwiftUI updateUIView passes")
        func imeCompositionPreservedAcrossUpdateUIView() async throws {
            let note = try makePortraitNote(imageCount: 2)
            let model = IMEHarnessModel(content: note)
            let host = UIHostingController(rootView: IMEHarnessView(model: model))
            let (window, previousWindow, _) = makeWindow()
            window.rootViewController = host
            window.makeKeyAndVisible()
            host.view.layoutIfNeeded()
            defer {
                if let editor = findEditor(in: host.view) {
                    editor.cancelPendingTasks()
                }
                window.endEditing(true)
                window.isHidden = true
                window.rootViewController = nil
                previousWindow?.makeKeyAndVisible()
            }
            try await wait("IME harness editor did not mount") { findEditor(in: host.view) != nil }
            let editor = try #require(findEditor(in: host.view))
            try await wait("IME harness editor did not finish initial focus") { editor.isFirstResponder }
            host.view.setNeedsLayout()
            host.view.layoutIfNeeded()
            editor.layoutIfNeeded()
            editor.setContentOffset(CGPoint(x: 0, y: 180), animated: false)
            editor.selectedRange = NSRange(location: 5, length: 0)
            editor.setMarkedText("nihao", selectedRange: NSRange(location: 5, length: 0))
            #expect(editor.markedTextRange != nil)
            let selectionBeforeUpdate = editor.selectedRange

            // 1. Repeated SwiftUI updateUIView pass with identical content while composing.
            model.supportsImages = false
            host.view.setNeedsLayout()
            host.view.layoutIfNeeded()
            try await wait("Same-content updateUIView pass did not run") { !editor.supportsImages }
            #expect(editor.markedTextRange != nil)
            #expect(editor.text.contains("nihao"))
            #expect(editor.selectedRange == selectionBeforeUpdate)
            #expect(abs(editor.contentOffset.y - 180) <= 1)

            // 2. External content change driving a real SwiftUI updateUIView pass while composing.
            let duringComposeExternal = RoomNoteContent(text: "External update while composing")
            model.content = duringComposeExternal
            model.supportsImages = true
            host.view.setNeedsLayout()
            host.view.layoutIfNeeded()
            try await wait("External-content updateUIView pass did not run") { editor.supportsImages }
            #expect(editor.markedTextRange != nil)
            #expect(editor.text.contains("nihao"))
            #expect(!editor.text.contains(duringComposeExternal.plainText))
            #expect(editor.selectedRange == selectionBeforeUpdate)
            #expect(abs(editor.contentOffset.y - 180) <= 1)

            // 3. Preserved path: ending composition lets the next real updateUIView sync external content,
            // and subsequent user edits flow back into the binding.
            editor.unmarkText()
            #expect(editor.markedTextRange == nil)
            let afterComposeExternal = RoomNoteContent(text: "External update after composing")
            model.content = afterComposeExternal
            model.supportsImages = false
            host.view.setNeedsLayout()
            host.view.layoutIfNeeded()
            try await wait("External update did not sync via updateUIView after unmarkText") {
                !editor.supportsImages && editor.text == afterComposeExternal.plainText
            }
            editor.selectedRange = NSRange(location: (editor.text as NSString).length, length: 0)
            editor.insertText(" + local")
            try await wait("Local edit did not propagate back to binding after composition") {
                model.content.plainText == "External update after composing + local"
            }
        }

        /// TC11: D6 400-line long note (with and without image; normal save & first save failure)
        /// remains scrollable to bottom above keyboard, saves cleanly through sheet dismissal,
        /// and preserves deferred disable/re-enable safety.
        @Test("TC11 long iOS notes scroll to bottom, save through sheet dismissal, and retry on failure", arguments: [false, true], [false, true])
        func longNoteScrollingAndSaveThroughSheetDismissal(withImage: Bool, failFirstSave: Bool) async throws {
            var blocks: [RoomNoteContent.Block] = [.text((0..<400).map { "Line \($0): scroll and edit this long note." }.joined(separator: "\n"))]
            if withImage {
                let data = try makePNG(width: 300, height: 900, color: .systemBlue)
                blocks.append(.image(RoomNoteImage(data: data, format: .png)))
                blocks.append(.text("\nAfter the image"))
            }
            let original = RoomNoteContent(blocks: blocks)
            var saved: RoomNoteContent?
            var closed = false
            var saveAttempts = 0

            try await withDependencies {
                $0.date.now = Date(timeIntervalSince1970: 1_700_000_000)
                $0[RoomNoteClipboardClient.self] = .init(hasContent: { true }, read: { original }, write: { _ in })
            } operation: {
                let access = RoomNotesAccess(revision: { nil }) { operation in
                    switch operation {
                    case .save,
                         .saveContent:
                        saveAttempts += 1
                        if failFirstSave, saveAttempts == 1 {
                            throw RoomNotesWire.Failure("Isolated save failure")
                        }
                        switch operation {
                        case let .save(_, text, _): saved = .init(text: text)
                        case let .saveContent(_, content, _): saved = content
                        default: break
                        }
                    default: break
                    }
                    return []
                }
                var closeHandler: ((Bool) async -> Bool)?
                let host = UIHostingController(rootView: RoomNotesView(
                    access: access,
                    title: "Isolated note",
                    newNote: true,
                    registerClose: { closeHandler = $0 },
                    close: { closed = true }
                ))
                let (window, previousWindow, hasScene) = makeWindow()
                let keyboard = KeyboardFrame()
                let observer = NotificationCenter.default.addObserver(forName: UIResponder.keyboardWillChangeFrameNotification, object: nil, queue: nil) { notification in
                    let frame = notification.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect
                    MainActor.assumeIsolated { keyboard.frame = frame }
                }
                window.rootViewController = host
                window.makeKeyAndVisible()
                host.view.layoutIfNeeded()
                defer {
                    NotificationCenter.default.removeObserver(observer)
                    window.endEditing(true)
                    window.isHidden = true
                    window.rootViewController = nil
                    previousWindow?.makeKeyAndVisible()
                }
                try await wait("Note editor did not mount") { findEditor(in: host.view) != nil && closeHandler != nil }
                let text = try #require(findEditor(in: host.view))
                host.view.setNeedsLayout()
                host.view.layoutIfNeeded()
                text.paste(nil)
                try await wait("Fixture paste did not load 400 lines") { text.text.contains("Line 399") }
                #expect(text.becomeFirstResponder())
                if hasScene {
                    try await wait("Keyboard did not appear for new note") {
                        guard let frame = keyboard.frame else { return false }
                        return frame.height > 100 && frame.minY < window.screen.bounds.maxY
                    }
                }
                #expect(text.textLayoutManager != nil)
                #expect(text.isScrollEnabled && text.panGestureRecognizer.isEnabled)
                text.setNeedsLayout()
                text.layoutIfNeeded()
                let end = NSRange(location: (text.text as NSString).length, length: 0)
                text.selectedRange = end
                UIView.performWithoutAnimation {
                    text.scrollRangeToVisible(end)
                    text.layoutIfNeeded()
                }
                try await wait("Tail caret did not scroll into viewport: caret=\(text.caretRect(for: text.endOfDocument)), bounds=\(text.bounds), cs=\(text.contentSize), off=\(text.contentOffset)") {
                    let caret = text.caretRect(for: text.endOfDocument)
                    guard text.contentOffset.y > 0, caret.intersects(text.bounds) else { return false }
                    if hasScene, let frame = keyboard.frame {
                        return text.convert(caret, to: window).maxY <= window.convert(frame, from: window.screen.coordinateSpace).minY + 1
                    }
                    return true
                }
                text.insertText("\nEdited at the bottom")
                try await wait { text.text.hasSuffix("Edited at the bottom") }
                let finish = try #require(closeHandler)
                let firstFinished = await finish(true)
                if failFirstSave {
                    #expect(!firstFinished)
                    try await wait("Editor did not re-enable after save failure") { text.isEditable && text.requestedEditable }
                    #expect(!closed && saved == nil)
                    #expect(text.text.hasSuffix("Edited at the bottom"))
                    let retryFinished = await finish(true)
                    #expect(retryFinished)
                } else {
                    #expect(firstFinished)
                }
                #expect(saveAttempts == (failFirstSave ? 2 : 1))
                #expect(closed && saved?.plainText.hasSuffix("Edited at the bottom") == true)
                #expect(saved?.images == original.images)
            }
        }

        /// TC11: Rapid disable & re-enable preserves editability guard without hanging.
        @Test("TC11 rapid disable and re-enable keeps editor safe")
        func rapidDisableAndReenable() async throws {
            let (window, previousWindow, _) = makeWindow()
            let controller = UIViewController()
            let editor = AgentNoteNativeTextView(frame: CGRect(x: 0, y: 0, width: 320, height: 240))
            controller.view.addSubview(editor)
            window.rootViewController = controller
            window.makeKeyAndVisible()
            defer {
                editor.cancelPendingTasks()
                window.endEditing(true)
                window.isHidden = true
                window.rootViewController = nil
                previousWindow?.makeKeyAndVisible()
            }
            try await wait("Editor did not become first responder") { editor.isFirstResponder }
            editor.updateEditable(false)
            #expect(editor.isFirstResponder && editor.isEditable && !editor.requestedEditable)
            #expect(!editor.canPerformAction(#selector(UIResponderStandardEditActions.paste(_:)), withSender: nil))
            #expect(!editor.canPerformAction(#selector(UIResponderStandardEditActions.cut(_:)), withSender: nil))

            editor.updateEditable(true)
            await Task.yield()
            try await Task.sleep(for: .milliseconds(20))
            #expect(editor.isFirstResponder && editor.isEditable && editor.requestedEditable)

            editor.updateEditable(false)
            try await wait("Deferred disable did not resign") { !editor.isFirstResponder && !editor.isEditable }
            editor.updateEditable(true)
            #expect(editor.isEditable && editor.requestedEditable)

            // Sibling P2-2 check: resignFirstResponder (as invoked by sheet pull-down endEditing(true))
            // clears suppressed software keyboard so refocusing restores the normal keyboard.
            let existing = AgentNoteNativeTextView(frame: CGRect(x: 0, y: 0, width: 320, height: 240))
            existing.selectOnFocus = true
            existing.attributedText = RoomNoteRichText.attributed(.init(text: "Existing note"))
            controller.view.addSubview(existing)
            defer { existing.cancelPendingTasks() }
            try await wait("Existing note did not enter initial suppressed-keyboard state") {
                existing.isFirstResponder && existing.suppressesSoftwareKeyboard && existing.inputView != nil
            }
            #expect(existing.resignFirstResponder())
            #expect(!existing.suppressesSoftwareKeyboard && existing.inputView == nil)
            #expect(existing.becomeFirstResponder())
            #expect(!existing.suppressesSoftwareKeyboard && existing.inputView == nil)
        }

        @MainActor @Observable
        final class IMEHarnessModel {
            var content: RoomNoteContent
            var supportsImages = true
            init(content: RoomNoteContent) {
                self.content = content
            }
        }

        private struct IMEHarnessView: View {
            @Bindable var model: IMEHarnessModel
            var body: some View {
                AgentNoteTextEditor(
                    content: $model.content,
                    selectAll: false,
                    supportsImages: model.supportsImages,
                    onError: { _ in },
                    onEscape: { }
                )
                .frame(width: 370, height: 320)
            }
        }

        @MainActor
        final class KeyboardFrame {
            var frame: CGRect?
        }
    }
#endif
