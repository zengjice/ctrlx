#if os(iOS)
    import CtrlxNetworking
    import Dependencies
    import SwiftUI
    import Testing
    import UIKit
    @testable import CtrlxCommon
    @testable import CtrlxCore

    @MainActor @Suite(.serialized)
    struct RoomNoteEditorScrollingTests {
        @Test("Long iOS notes retain a visible caret above the keyboard and save through sheet dismissal", arguments: [false, true], [false, true])
        func longContentCanBeEditedAtTheBottom(withImage: Bool, failFirstSave: Bool) async throws {
            var blocks: [RoomNoteContent.Block] = [.text((0..<400).map { "Line \($0): scroll and edit this long note." }.joined(separator: "\n"))]
            if withImage {
                let image = UIGraphicsImageRenderer(size: .init(width: 300, height: 900)).image { _ in
                    UIColor.blue.setFill()
                    UIRectFill(.init(x: 0, y: 0, width: 300, height: 900))
                }
                try blocks.append(.image(.init(data: #require(image.pngData()), format: .png)))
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
                let presentation = SheetPresentation()
                let host = UIHostingController(rootView: SheetFixture(presentation: presentation, access: access, close: { closed = true }))
                let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
                let previousWindow = scene.keyWindow
                let window = UIWindow(windowScene: scene)
                let keyboard = KeyboardFrame()
                let observer = NotificationCenter.default.addObserver(forName: UIResponder.keyboardWillChangeFrameNotification, object: nil, queue: nil) { notification in
                    let frame = notification.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect
                    MainActor.assumeIsolated { keyboard.frame = frame }
                }
                window.rootViewController = host
                window.makeKeyAndVisible()
                defer {
                    NotificationCenter.default.removeObserver(observer)
                    window.endEditing(true)
                    host.dismiss(animated: false)
                    window.isHidden = true
                    window.rootViewController = nil
                    previousWindow?.makeKeyAndVisible()
                }
                presentation.isPresented = true
                try await wait("The presented sheet has no Note editor") { host.presentedViewController.map { editor(in: $0.view) != nil } == true }
                let sheet = try #require(host.presentedViewController)
                let text = try #require(editor(in: sheet.view))
                text.paste(nil)
                try await wait("The fixture paste did not load the long note") { text.text.contains("Line 399") }
                #expect(text.becomeFirstResponder())
                try await wait("The sheet keyboard did not appear: \(String(describing: keyboard.frame))") {
                    guard let frame = keyboard.frame else { return false }
                    return frame.height > 100 && frame.minY < window.screen.bounds.maxY
                }
                #expect(text.isScrollEnabled && text.panGestureRecognizer.isEnabled)
                #expect(text.contentSize.height > text.bounds.height * 5)
                let end = NSRange(location: (text.text as NSString).length, length: 0)
                text.selectedRange = end
                text.scrollRangeToVisible(end)
                try await wait("Tail: \(text.convert(text.caretRect(for: text.endOfDocument), to: window)); bounds: \(text.bounds); keyboard: \(String(describing: keyboard.frame))") {
                    let caret = text.caretRect(for: text.endOfDocument)
                    guard let frame = keyboard.frame else { return false }
                    return text.contentOffset.y > 0 && caret.intersects(text.bounds)
                        && text.convert(caret, to: window).maxY <= window.convert(frame, from: window.screen.coordinateSpace).minY + 1
                }
                text.insertText("\nEdited at the bottom")
                try await wait { text.text.hasSuffix("Edited at the bottom") }
                let controller = try #require(sheet.presentationController)
                try await wait("Unexpected sheet delegate: \(String(describing: controller.delegate))") { controller.delegate is RoomNotesSheetDismissal.Controller }
                let delegate = try #require(controller.delegate as? RoomNotesSheetDismissal.Controller)
                #expect(delegate.presentationControllerShouldDismiss(controller) == false)
                delegate.presentationControllerDidAttemptToDismiss(controller)
                if failFirstSave {
                    try await wait { saveAttempts == 1 }
                    try await Task.sleep(for: .milliseconds(100))
                    #expect(!closed && presentation.isPresented && saved == nil)
                    #expect(text.text.hasSuffix("Edited at the bottom"))
                    delegate.presentationControllerDidAttemptToDismiss(controller)
                }
                try await wait("Sheet remained presented after saving; closed=\(closed), attempts=\(saveAttempts)") { closed && host.presentedViewController == nil }
                #expect(saveAttempts == (failFirstSave ? 2 : 1))
                #expect(closed && saved?.plainText.hasSuffix("Edited at the bottom") == true)
                #expect(saved?.images == original.images)
            }
        }

        @Test("Saving or closing a focused iOS note editor does not re-enter AttributeGraph", arguments: [false, true])
        func savingOrClosingFocusedNoteEditorDoesNotHang(hasContent: Bool) async throws {
            var saved: RoomNoteContent?
            var closed = false
            var saveAttempts = 0
            var registeredClose: ((Bool) async -> Bool)?
            try await withDependencies {
                $0.date.now = Date(timeIntervalSince1970: 1_700_000_000)
                $0[RoomNoteClipboardClient.self] = .init(hasContent: { false }, read: { nil }, write: { _ in })
            } operation: {
                let access = RoomNotesAccess(revision: { nil }) { operation in
                    if case let .save(_, text, _) = operation {
                        saveAttempts += 1
                        try await Task.sleep(for: .milliseconds(30))
                        saved = .init(text: text)
                    }
                    return []
                }
                let presentation = SheetPresentation()
                let host = UIHostingController(rootView: SheetFixture(
                    presentation: presentation,
                    access: access,
                    registerClose: { registeredClose = $0 },
                    close: { closed = true }
                ))
                let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
                let previousWindow = scene.keyWindow
                let window = UIWindow(windowScene: scene)
                window.rootViewController = host
                window.makeKeyAndVisible()
                defer {
                    window.endEditing(true)
                    host.dismiss(animated: false)
                    window.isHidden = true
                    window.rootViewController = nil
                    previousWindow?.makeKeyAndVisible()
                }
                presentation.isPresented = true
                try await wait("The presented sheet has no Note editor") { host.presentedViewController.map { editor(in: $0.view) != nil } == true }
                let sheet = try #require(host.presentedViewController)
                let text = try #require(editor(in: sheet.view))
                try await wait("The note editor did not become first responder") { text.isFirstResponder }
                if hasContent {
                    text.insertText("Focused save check")
                    try await wait { text.text == "Focused save check" }
                }
                let closeHandler = try #require(registeredClose)
                #expect(text.isFirstResponder)
                let finished = await closeHandler(true)
                #expect(finished)
                try await wait("Sheet remained presented after closing focused note editor") { closed && host.presentedViewController == nil }
                #expect(saveAttempts == (hasContent ? 1 : 0))
                if hasContent {
                    #expect(saved?.plainText == "Focused save check")
                } else {
                    #expect(saved == nil)
                }
            }
        }

        @Test("Save failure restores iOS note editor editability so the user can edit and retry")
        func saveFailureRestoresFocusedNoteEditorEditability() async throws {
            var saved: RoomNoteContent?
            var closed = false
            var saveAttempts = 0
            var registeredClose: ((Bool) async -> Bool)?
            try await withDependencies {
                $0.date.now = Date(timeIntervalSince1970: 1_700_000_000)
                $0[RoomNoteClipboardClient.self] = .init(hasContent: { false }, read: { nil }, write: { _ in })
            } operation: {
                let access = RoomNotesAccess(revision: { nil }) { operation in
                    if case let .save(_, text, _) = operation {
                        saveAttempts += 1
                        try await Task.sleep(for: .milliseconds(30))
                        if saveAttempts == 1 {
                            throw RoomNotesWire.Failure("Isolated save failure")
                        }
                        saved = .init(text: text)
                    }
                    return []
                }
                let presentation = SheetPresentation()
                let host = UIHostingController(rootView: SheetFixture(
                    presentation: presentation,
                    access: access,
                    registerClose: { registeredClose = $0 },
                    close: { closed = true }
                ))
                let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
                let previousWindow = scene.keyWindow
                let window = UIWindow(windowScene: scene)
                window.rootViewController = host
                window.makeKeyAndVisible()
                defer {
                    window.endEditing(true)
                    host.dismiss(animated: false)
                    window.isHidden = true
                    window.rootViewController = nil
                    previousWindow?.makeKeyAndVisible()
                }
                presentation.isPresented = true
                try await wait("The presented sheet has no Note editor") { host.presentedViewController.map { editor(in: $0.view) != nil } == true }
                let sheet = try #require(host.presentedViewController)
                let text = try #require(editor(in: sheet.view))
                try await wait("The note editor did not become first responder") { text.isFirstResponder }
                text.insertText("Retry after failure")
                try await wait { text.text == "Retry after failure" }
                let closeHandler = try #require(registeredClose)
                let firstFinished = await closeHandler(true)
                #expect(!firstFinished)
                try await wait("Editor was not re-enabled after save failure") { text.isEditable && text.requestedEditable }
                #expect(!closed && presentation.isPresented && saved == nil)
                #expect(text.becomeFirstResponder())
                text.insertText(" + second edit")
                try await wait { text.text == "Retry after failure + second edit" }
                let secondFinished = await closeHandler(true)
                #expect(secondFinished)
                try await wait("Sheet remained presented after retry save") { closed && host.presentedViewController == nil }
                #expect(saveAttempts == 2)
                #expect(saved?.plainText == "Retry after failure + second edit")
            }
        }

        @Test("AgentNoteNativeTextView defers disabling a mounted first responder and cancels on quick re-enable")
        func noteEditorDefersDisablingFirstResponder() async throws {
            let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
            let previousWindow = scene.keyWindow
            let window = UIWindow(windowScene: scene)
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
            try await wait("Note editor did not focus after moving to window") { editor.isFirstResponder }
            editor.updateEditable(false)
            #expect(editor.isFirstResponder, "updateUIView must not synchronously resign first responder")
            #expect(editor.isEditable, "updateUIView must not synchronously call setEditable(false) on a mounted first responder")
            #expect(!editor.requestedEditable)
            #expect(!editor.canPerformAction(#selector(UIResponderStandardEditActions.paste(_:)), withSender: nil))
            #expect(!editor.canPerformAction(#selector(UIResponderStandardEditActions.cut(_:)), withSender: nil))

            // Quick re-enable before the deferred task runs must cancel it cleanly.
            editor.updateEditable(true)
            await Task.yield()
            try await Task.sleep(for: .milliseconds(20))
            #expect(editor.isFirstResponder && editor.isEditable && editor.requestedEditable)

            editor.updateEditable(false)
            try await wait("Deferred disable did not resign and disable the note editor") { !editor.isFirstResponder && !editor.isEditable }
            editor.updateEditable(true)
            #expect(editor.isEditable && editor.requestedEditable)
        }

        @Test("AgentWorkflowTextInput defers resigning and disabling a mounted first responder out of updateUIView")
        func workflowTextInputDefersResignAndDisable() async throws {
            let png = try #require(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAIAAAACCAYAAABytg0kAAAAEUlEQVR4nGNQaPjQAMIMMAYARzIIQdQEEEMAAAAASUVORK5CYII="))
            let note = try RoomNoteContent(blocks: [.text("Injected"), .image(RoomNoteRichText.image(png))])
            let encoded = try JSONEncoder().encode(note)
            try await withDependencies {
                $0[ClipboardClient.self].getData = { $0 == RoomNoteClipboardClient.contentType ? encoded : nil }
            } operation: {
                let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
                let previousWindow = scene.keyWindow
                let window = UIWindow(windowScene: scene)
                let controller = UIViewController()
                var text = "Keep hidden draft"
                var pastedImages: [AgentWorkflowImageSource] = []
                let representable = AgentWorkflowTextInput(
                    title: "Draft",
                    text: .init(get: { text }, set: { text = $0 }),
                    isEditable: true,
                    receive: { pastedImages = $0 }
                )
                let coordinator = representable.makeCoordinator()
                let input = AgentWorkflowTextInput.TextView(frame: CGRect(x: 0, y: 0, width: 320, height: 120))
                input.text = text
                input.delegate = coordinator
                input.receive = { pastedImages = $0 }
                controller.view.addSubview(input)
                window.rootViewController = controller
                window.makeKeyAndVisible()
                defer {
                    input.cancelPendingInteraction()
                    window.endEditing(true)
                    window.isHidden = true
                    window.rootViewController = nil
                    previousWindow?.makeKeyAndVisible()
                }
                #expect(input.becomeFirstResponder())
                input.selectedRange = NSRange(location: 0, length: 4)
                input.updateInteraction(isVisible: false, isEditable: true)
                #expect(input.isFirstResponder, "Hiding must not synchronously resign first responder inside updateUIView")
                #expect(!input.acceptsEditing)
                #expect(!coordinator.textView(input, shouldChangeTextIn: NSRange(location: 0, length: 0), replacementText: "x"))
                #expect(!input.canPerformAction(#selector(UIResponderStandardEditActions.paste(_:)), withSender: nil))
                #expect(!input.canPerformAction(#selector(UIResponderStandardEditActions.cut(_:)), withSender: nil))
                input.cut(nil)
                input.paste(nil)
                #expect(input.text == "Keep hidden draft" && pastedImages.isEmpty)
                try await wait("Deferred hide did not resign first responder") { !input.isFirstResponder && input.isEditable }

                // Preserved visible + editable path accepts typing, cut, and image paste again.
                input.updateInteraction(isVisible: true, isEditable: true)
                #expect(input.acceptsEditing)
                #expect(input.becomeFirstResponder())
                #expect(coordinator.textView(input, shouldChangeTextIn: NSRange(location: 0, length: 0), replacementText: "x"))
                input.selectedRange = NSRange(location: 0, length: 4)
                #expect(input.canPerformAction(#selector(UIResponderStandardEditActions.cut(_:)), withSender: nil))
                input.paste(nil)
                #expect(pastedImages.count == 1)

                input.updateInteraction(isVisible: true, isEditable: false)
                #expect(input.isFirstResponder && input.isEditable && !input.requestedEditable && !input.acceptsEditing)
                #expect(!coordinator.textView(input, shouldChangeTextIn: NSRange(location: 0, length: 0), replacementText: "x"))
                #expect(!input.canPerformAction(#selector(UIResponderStandardEditActions.paste(_:)), withSender: nil))
                #expect(!input.canPerformAction(#selector(UIResponderStandardEditActions.cut(_:)), withSender: nil))

                // Quick re-enable cancels the pending disable before it fires.
                input.updateInteraction(isVisible: true, isEditable: true)
                await Task.yield()
                try await Task.sleep(for: .milliseconds(20))
                #expect(input.isFirstResponder && input.isEditable && input.requestedEditable && input.acceptsEditing)

                input.updateInteraction(isVisible: true, isEditable: false)
                try await wait("Deferred disable did not resign and disable workflow text input") { !input.isFirstResponder && !input.isEditable }
                input.updateInteraction(isVisible: true, isEditable: true)
                #expect(input.isEditable && input.requestedEditable && input.acceptsEditing)
            }
        }

        @Test("Opening an existing iOS note selects all without auto-copying; Copy handles full, empty, and partial selections")
        func openingExistingNoteSelectsAllAndSupportsCopy() async throws {
            var copied: RoomNoteContent?
            var copyNotified = 0
            try await withDependencies {
                $0.date.now = Date(timeIntervalSince1970: 1_700_000_000)
                $0[RoomNoteClipboardClient.self] = .init(hasContent: { false }, read: { nil }, write: { copied = $0 })
            } operation: {
                let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
                let previousWindow = scene.keyWindow
                let window = UIWindow(windowScene: scene)
                let controller = UIViewController()
                let existing = AgentNoteNativeTextView(frame: CGRect(x: 0, y: 0, width: 320, height: 240))
                let text = "Hello 中文 note"
                existing.attributedText = RoomNoteRichText.attributed(.init(text: text))
                existing.selectOnFocus = true
                existing.onCopyNote = { copyNotified += 1 }
                controller.view.addSubview(existing)
                window.rootViewController = controller
                window.makeKeyAndVisible()
                defer {
                    existing.cancelPendingTasks()
                    window.endEditing(true)
                    window.isHidden = true
                    window.rootViewController = nil
                    previousWindow?.makeKeyAndVisible()
                }
                let fullLength = (text as NSString).length
                try await wait("Existing iOS note did not auto-select all on focus") {
                    existing.isFirstResponder && existing.selectedRange == NSRange(location: 0, length: fullLength)
                }
                #expect(copied == nil)

                // Copy on auto-selected full note writes the whole note and triggers feedback.
                existing.copy(nil)
                #expect(copied?.plainText == text && copyNotified == 1)

                // Empty-selection copy still copies the whole note and triggers feedback.
                copied = nil
                existing.selectedRange = NSRange(location: fullLength, length: 0)
                existing.copy(nil)
                #expect(copied?.plainText == text && copyNotified == 2)

                // Partial selection copies only that range without whole-note feedback.
                copied = nil
                existing.selectedRange = NSRange(location: 0, length: 5)
                existing.copy(nil)
                #expect(copied?.plainText == "Hello" && copyNotified == 2)

                // New note editor keeps selectOnFocus disabled and places caret at end.
                let newDraft = AgentNoteNativeTextView(frame: CGRect(x: 0, y: 0, width: 320, height: 240))
                newDraft.attributedText = RoomNoteRichText.attributed(.init(text: text))
                newDraft.selectOnFocus = false
                controller.view.addSubview(newDraft)
                defer { newDraft.cancelPendingTasks() }
                try await wait("New iOS note editor did not focus with caret at end") {
                    newDraft.isFirstResponder && newDraft.selectedRange == NSRange(location: fullLength, length: 0)
                }
            }
        }

        @Observable
        final class SheetPresentation {
            var isPresented = false
        }

        @MainActor
        final class KeyboardFrame {
            var frame: CGRect?
        }

        private struct SheetFixture: View {
            @Bindable var presentation: SheetPresentation
            let access: RoomNotesAccess
            var registerClose: (@escaping (Bool) async -> Bool) -> Void = { _ in }
            let close: () -> Void

            var body: some View {
                Color.clear
                    .sheet(isPresented: $presentation.isPresented) {
                        RoomNotesView(access: access, title: "Isolated note", newNote: true, registerClose: registerClose) {
                            presentation.isPresented = false
                            close()
                        }
                        .presentationDetents([.large])
                        .presentationDragIndicator(.visible)
                        .presentationContentInteraction(.scrolls)
                    }
            }
        }

        private func editor(in view: UIView) -> AgentNoteNativeTextView? {
            if let editor = view as? AgentNoteNativeTextView {
                return editor
            }
            return view.subviews.compactMap { editor(in: $0) }.first
        }

        private func wait(_ failure: @autoclosure () -> String = "The isolated Note editor did not reach the expected layout.", _ predicate: () -> Bool) async throws {
            for _ in 0..<200 {
                if predicate() {
                    return
                }
                try await Task.sleep(for: .milliseconds(20))
            }
            throw RoomNotesWire.Failure(failure())
        }
    }
#endif
